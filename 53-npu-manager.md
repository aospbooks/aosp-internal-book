# Chapter 53: NPU Manager

Modern phones ship a neural processing unit (NPU). The NPU is a fixed-function
accelerator. It runs the matrix multiplications behind on-device speech, vision,
and generative models far more efficiently than the CPU or GPU.

Until Android 17, the platform did not control which apps could use the NPU. An
app loaded its model, mapped its weights, and handed work to the vendor's NPU
driver directly. If two apps each wanted a multi-gigabyte model resident at the
same time, they collided in a fixed memory pool. The loser got an out-of-memory
error or a silent eviction. There was no priority, no admission control, and no
shared notion of "this buffer holds model weights, protect it."

Android 17 introduces the **NPU Manager**: a new mainline APEX module
(`com.android.npumanager`) plus a paired vendor HAL (`android.hardware.npu`).
Together they turn the NPU into a managed, multi-tenant resource. Apps no longer
load models whenever they want. They *ask* the NPU Manager whether they should
load a model. The service answers based on a pluggable policy, the priority of
the app that makes the request, and a memory budget.

A Rust NDK gives native AI runtimes a way to allocate protected NPU buffers.
A Rust `INpuAllocator` Binder service handles allocation and loading on the service
side. A kernel primitive, `/dev/wrapfd`, backs those buffers. The primitive lets
the kernel enforce the memory-protection state of the buffers, even as file
descriptors move between processes.

This chapter explains the module from top to bottom. First, it shows why the
module exists in Android 17 and describes the APEX, flags, and module SDK. Then
it covers admission control, `WorkStatusListener`, and the priority and
permission model. Next, it details the Rust NDK, the Rust `INpuAllocator`
service, the `android.hardware.npu` v1 HAL contract, and `libwrapfd`. Last, it
covers CTS `DelegateApp` testing with LiteRT.

---

## 53.1 Why a Manager, and Why a Module

### 53.1.1 The problem: an unmanaged shared accelerator

An NPU has a small amount of dedicated (or carved-out) memory and a single
command queue. A large language model's weights alone can be 1-2 GB. If a
foreground assistant app and a background photo-categorizer both try to keep
their models resident, the device runs out of NPU-accessible memory. The vendor
driver then fails one of them, in whatever order the requests happen to arrive.
Nothing in the platform says that the foreground assistant should win. Nothing
says that the platform should politely ask the background job to release its
model first.

The NPU Manager adds exactly that missing layer. It does **not** run inferences
itself and it does not replace the vendor NPU driver. It is an arbitration and
bookkeeping service that sits between apps and the hardware. It decides *when*
an app may load a model and *whose* model it evicts under pressure. It also
decides *how* to allocate and protect the buffers that hold those models.

### 53.1.2 Why ship it as a mainline module

The manager is an updatable APEX, not part of the platform image. This lets
Google iterate on admission-control policy independently of the yearly OS
release. The loading policies, the budget heuristics, and the NDK can all change
through a module update. The file `packages/modules/NpuManager/apex/Android.bp`
defines the APEX as `com.android.npumanager` with `min_sdk_version: "36"`. Two
flags gate the APEX:

- A build-time release flag, `RELEASE_NPUMANAGER_MODULE`, selects whether the
  build system builds the APEX, its bootclasspath and systemserver fragments, and
  its module SDK. Every Soong module in the APEX wraps its `enabled:` field in
  `select(release_flag("RELEASE_NPUMANAGER_MODULE"), ...)`.
- A runtime aconfig flag, `npumanager_enabled`, gates `NpuManagerService`
  startup in `SystemServer` (`frameworks/base/services/java/com/android/server/SystemServer.java:1680`)
  and platform manifest and API declarations. In Android 17 QPR2, the module's
  own framework classes remove `@FlaggedApi(Flags.FLAG_NPUMANAGER_ENABLED)`, while
  `packages/modules/NpuManager/flags/npumanager_flags.aconfig:20-26` keeps the
  exported declaration in the `machine_learning` namespace.
- Feature-specific aconfig flags in `flags/npumanager_flags.aconfig` govern
  newer capabilities. Five flags are enabled in `cp4a`: `request_unload_reason`,
  `opportunistic_priority`, `memory_preempt_reuse`, `work_status_listener`, and
  `default_policy_config`. One flag, `npumanager_use_npu_permission`, is enabled
  in `trunk_staging` for SDK 38+ gating. The legacy
  `npumanager_block_missing_feature` flag was removed in Android 17 QPR2.

The APEX contributes code at two classpath levels, both visible in the
`apex/Android.bp`. The first level is a `bootclasspath_fragment`
(`com.android.npumanager-bootclasspath-fragment`) that carries the framework
library `framework-npumanager`. The second is a `systemserverclasspath_fragment`
that carries the service `service-npumanager`. This is the standard split for a
module that exposes a framework-side `@SystemApi` *and* runs logic inside
`system_server`.

### 53.1.3 Its own module SDK

Because vendor and other-module code needs to build against the manager's
interfaces, the same `apex/Android.bp` defines a module SDK:

```
// Source: packages/modules/NpuManager/apex/Android.bp
sdk {
    enabled: select(release_flag("RELEASE_NPUMANAGER_MODULE"), {
        true: true,
        false: false,
    }),
    name: "npumanager-module-sdk",
    apexes: [
        "com.android.npumanager",
    ],
}
```

The module ships `npumanager-module-sdk`. This makes `com.android.npumanager` a
self-contained, separately buildable module. Consumers snapshot the SDK and
compile against the exported classpath fragments. They do not compile against
the live source tree.

### 53.1.4 The pieces and how they connect

The following diagram shows the major components of the NPU Manager and the
boundary each lives behind.

#### NPU Manager component overview

```mermaid
flowchart LR
    subgraph App["App process"]
        API["NpuManager<br/>(@SystemApi framework class)"]
        NDK["Rust NDK<br/>(ANpuBuffer / ANpuManager_AllocRequest)"]
    end
    subgraph SS["system_server (service-npumanager)"]
        Svc["NpuManagerServiceImpl<br/>(INpuManagerService.Stub)"]
        Policy["NpuModelLoadingPolicy<br/>(StatusQuo | TurnTaking | Budget)"]
        Prio["PriorityManager"]
        Alloc["NpuAllocatorImpl / NpuAllocator<br/>(INpuAllocator service)"]
    end
    subgraph Vendor["Vendor process"]
        HAL["android.hardware.npu<br/>(IScheduling HAL v1)"]
    end
    subgraph Kern["Kernel"]
        Heap["/dev/dma_heap"]
        Wrap["/dev/wrapfd driver"]
    end

    API -->|"requestCanLoadModel() / setPolicy()"| Svc
    Svc -->|"WorkStatusListener"| API
    Svc --> Policy
    Policy --> Prio
    Prio <-->|"SchedulingConfig / WorkInfo"| HAL
    NDK -->|"getBuffers() / loadFileSegmentToBuffer()"| Alloc
    Svc --> Alloc
    Prio ~~~ Heap
    Prio ~~~ Wrap
    Alloc -->|"alloc_with_name()"| Heap
    Alloc -->|"wrapfd::wrap() / wrapfd::load()"| Wrap
```

## 53.2 The Framework Surface

### 53.2.1 The NpuManager system service

Apps reach the manager through the `NpuManager` class
(`packages/modules/NpuManager/framework/java/android/npumanager/NpuManager.java:41-43`).
The framework registers this `@SystemApi` class under `Context.NPU_SERVICE` (the
string `"npu"`). The `@FlaggedApi(Flags.FLAG_NPUMANAGER_ENABLED)` annotation was
removed from `NpuManager` in Android 17 QPR2. The class is a thin client over
the binder interface `INpuManagerService`. The registration happens in
`NpuManagerFrameworkInitializer.registerServiceWrappers()` via
`SystemServiceRegistry.registerContextAwareService(Context.NPU_SERVICE, ...)`.

The binder contract is small and is, deliberately, *not* a "run my model"
interface. From
`packages/modules/NpuManager/framework/java/android/npumanager/INpuManagerService.aidl:31-50`:

```java
// Source: framework/java/android/npumanager/INpuManagerService.aidl
interface INpuManagerService {
    @PermissionManuallyEnforced
    void canLoadModel(in ModelLoadRequestParcelable request, in IModelLoadCallback callback);
    @PermissionManuallyEnforced
    void cancelModelLoad(in ModelLoadRequestParcelable request);
    @PermissionManuallyEnforced
    void notifyModelLoaded(in ModelLoadRequestParcelable request);
    @PermissionManuallyEnforced
    void notifyModelUnloaded(in ModelLoadRequestParcelable request);
    @PermissionManuallyEnforced
    void setPolicy(int policy, in PersistableBundle policyParams);

    /** For memory management. */
    INpuAllocator createAllocator(INpuAllocatorCallback callback);

    @PermissionManuallyEnforced
    void addWorkStatusListener(in IWorkStatusListener listener);
    @PermissionManuallyEnforced
    void removeWorkStatusListener(in IWorkStatusListener listener);
}
```

Three methods handle *admission control* (`canLoadModel`, `cancelModelLoad`,
`setPolicy`). Two are *honesty* notifications that the app must send back
(`notifyModelLoaded`, `notifyModelUnloaded`). One returns the *memory
management* allocator (`createAllocator`). Two register and unregister NPU work
observers (`addWorkStatusListener`, `removeWorkStatusListener`).

The model-management and listener calls require the
`android.Manifest.permission.ACCESS_NPU_MODEL_MANAGER_API` permission. The
framework-side `NpuManager` methods carry
`@RequiresPermission(ACCESS_NPU_MODEL_MANAGER_API)`. On the service side,
`setPolicy()`, `addWorkStatusListener()`, and `removeWorkStatusListener()` call
`NpuManagerServiceImpl.enforceModelManagerPermissions()`. The remaining
`@PermissionManuallyEnforced` entry points still perform no permission check of
their own.

### 53.2.2 The request, sizes, and priorities

An app describes a model with `ModelLoadRequest`
(`framework/java/android/npumanager/ModelLoadRequest.java`). The app builds the
request with an id, a coarse size bucket, and a priority. The size is not a byte
count but one of three buckets. The `NpuModelSize` enum
(`framework/java/android/npumanager/NpuModelSize.aidl`) defines them with bare,
unprefixed names (`LESS_THAN_1GB`, `BETWEEN_1GB_AND_2GB`, `GREATER_THAN_2G`).
`NpuManager` re-exports them as prefixed constants:

- `NPU_MODEL_SIZE_LESS_THAN_1GB` (`NpuModelSize.LESS_THAN_1GB`)
- `NPU_MODEL_SIZE_BETWEEN_1GB_AND_2GB` (`NpuModelSize.BETWEEN_1GB_AND_2GB`)
- `NPU_MODEL_SIZE_GREATER_THAN_2G` (`NpuModelSize.GREATER_THAN_2G`)

The model priority on the request itself (`ModelLoadRequestParcelable.aidl:41-43`)
uses three constants on `NpuManager`:

- `NPU_MODEL_PRIORITY_NORMAL` (`0`) — standard foreground or active model load.
- `NPU_MODEL_PRIORITY_OPPORTUNISTIC` (`100`) — added in Android 17 QPR2 behind
  `opportunistic_priority` (`NpuManager.java:246-249`, enabled in `cp4a`) for
  jobs that should run immediately or not at all.
- `NPU_MODEL_PRIORITY_BACKGROUND` (`1000`) — deferrable background load.

In `BudgetModelLoadingPolicy` (`BudgetModelLoadingPolicy.java:248,276`), only
`NPU_MODEL_PRIORITY_NORMAL` requests send
`NPU_MODEL_UNLOAD_REASON_YIELD_IF_IDLE` to loaded models owned by a higher or
recently-completed equal UID. Opportunistic and background requests receive
`NPU_MODEL_LOAD_STATUS_NOT_PRIORITIZED` instead.

This model priority is different from the fine-grained 0-1000 UID priority
that the service derives from `ActivityManager` importance (see 53.4). It is
also different from the buffer priority on the NDK side. Three different
priority notions live in this module. Keep them separate when you read the code.

### 53.2.3 The asynchronous admission protocol

Apps call `NpuManager.requestCanLoadModel()` (`NpuManager.java:332-344`), which
forwards to `INpuManagerService.canLoadModel()`. It does not return a yes or no
answer. The app passes a callback and `Executor`, and the service answers later,
possibly more than once, through `IModelLoadCallback`. On the framework side,
`NpuManager.ModelLoadCallbackWrapper` wraps that callback. `NpuManager` defines
the status values:

- `NPU_MODEL_LOAD_STATUS_CAN_LOAD_NOW` (0): load it now.
- `NPU_MODEL_LOAD_STATUS_WAIT_FOR_UNLOAD` (1): the service frees memory for you.
  Wait for a follow-up.
- `NPU_MODEL_LOAD_STATUS_NOT_PRIORITIZED` (2): another app outranks you. Do not
  load.

After the app loads the model, it must call `notifyModelLoaded()`. When the app
finishes with the model, or when the service asks through
`ModelLoadRequestCallback.onRequestUnloadModel(ModelLoadRequest, int)`, it must
call `notifyModelUnloaded()`. Behind `request_unload_reason` (enabled in
`cp4a`), the two-argument overload delivers `NPU_MODEL_UNLOAD_REASON_PREEMPTED`
(0) or `NPU_MODEL_UNLOAD_REASON_YIELD_IF_IDLE` (1)
(`ModelLoadRequestCallback.java:57-59`). The single-argument
`onRequestUnloadModel(ModelLoadRequest)` is `@Deprecated`
(`ModelLoadRequestCallback.java:68-69`), though
`ModelLoadCallbackWrapper.onRequestUnloadModelWithReason()`
(`NpuManager.java:93-101`) still invokes both overloads for compatibility. The
service trusts the app to report both load and unload. The terminal callback
`onModelLoadRequestComplete()` delivers either
`NPU_MODEL_LOAD_REQUEST_STATUS_CANCELLED` (3) or
`NPU_MODEL_LOAD_REQUEST_STATUS_COMPLETE` (4), after which no further updates
arrive for that request.

The policy drives the state machine that an app's request moves through:

#### Model load admission state machine

```mermaid
stateDiagram-v2
    [*] --> PendingLoad : canLoadModel
    PendingLoad --> Loaded : CAN_LOAD_NOW then notifyModelLoaded
    PendingLoad --> NotPrioritized : NOT_PRIORITIZED
    PendingLoad --> WaitForUnload : WAIT_FOR_UNLOAD
    WaitForUnload --> Loaded : CAN_LOAD_NOW then notifyModelLoaded
    NotPrioritized --> PendingLoad : higher-priority slot frees up
    Loaded --> Unloading : onRequestUnloadModel
    Unloading --> [*] : notifyModelUnloaded then COMPLETE
    PendingLoad --> [*] : cancelModelLoad then CANCELLED
    NotPrioritized --> [*] : cancelModelLoad then CANCELLED
```

### 53.2.4 WorkStatusListener and WorkInfo

Android 17 QPR2 adds `@SystemApi` work-lifecycle telemetry behind
`com.android.npumanager.work_status_listener`
(`flags/npumanager_flags.aconfig:38-44`, enabled in `cp4a`). Privileged callers
holding `ACCESS_NPU_MODEL_MANAGER_API` register a `WorkStatusListener`
(`framework/java/android/npumanager/WorkStatusListener.java:25-51`) with
`NpuManager.addWorkStatusListener(Executor, WorkStatusListener)` and unregister
with `removeWorkStatusListener(WorkStatusListener)` (`NpuManager.java:485-553`).

The listener mirrors the three HAL `ISchedulingCallback` events:

- `onWorkRequested(WorkInfo)` — invoked when the NPU HAL receives a work
  request.
- `onWorkStarted(WorkInfo, int)` — delivers `NpuManager.START_REASON_INITIAL`
  (0) or `START_REASON_RESUMED` (1).
- `onWorkEnded(WorkInfo, int)` — delivers `END_REASON_CANCELLED_USER` (0),
  `END_REASON_PREEMPTED` (1), `END_REASON_PAUSED` (2), `END_REASON_FAILED` (3),
  or `END_REASON_COMPLETED` (4) (`NpuManager.java:448-471`).

`WorkInfo` (`framework/java/android/npumanager/WorkInfo.java:36-143`) is a
`Parcelable` wrapper around `WorkInfoParcelable`. It exposes `getId()`,
`getGroupId()` (a `UUID` or `null`), `getUid()`, `getPid()`,
`getOriginalUid()`, `getFeatureId()`, `getJobPriority()`,
`getEffectivePriority()`, `getTimestamp()` (`Duration`), and
`getDeviceNumber()`. In `NpuManagerServiceImpl`
(`NpuManagerServiceImpl.java:89-125,358-440`), `mSchedulingCallback` converts
each HAL `android.hardware.npu.WorkInfo` via `convertWorkInfo()` and broadcasts
it to registered `IWorkStatusListener` proxies using a
`RemoteCallbackList<IWorkStatusListener>`.

## 53.3 Admission Control and the Three Policies

The service implementation
(`packages/modules/NpuManager/service/java/com/android/server/npumanager/NpuManagerServiceImpl.java`)
holds a single `NpuModelLoadingPolicy` and forwards every `canLoadModel`,
`notifyModelLoaded`, `notifyModelUnloaded`, and `cancelModelLoad` directly to it.
At startup, `getInitialPolicy()` (`NpuManagerServiceImpl.java:502-528`) checks
`Flags.defaultPolicyConfig()` (enabled in `cp4a`). When enabled, it reads the
`config_defaultNpuModelLoadingPolicy` string resource (`"status-quo"`,
`"turn-taking"`, or `"budget"`) so device overlays can choose a non-default
startup policy. `setPolicy()` swaps the policy object at runtime via a switch
over the three policy constants. `NpuModelLoadingPolicy` is the abstract base.
There are three concrete implementations.

### 53.3.1 StatusQuo: no arbitration

`StatusQuoModelLoadingPolicy`
(`service/java/com/android/server/npumanager/StatusQuoModelLoadingPolicy.java`) is
the fallback default when no overlay overrides `config_defaultNpuModelLoadingPolicy`. Its `canLoadModel()` immediately answers `CAN_LOAD_NOW` for everyone
and tracks callbacks only so it can fire `onModelLoadRequestComplete()` on
cancel or unload. It is the bypass that preserves pre-17 behavior when nobody
changes the policy. The policy "mimics the behavior prior to the introduction of
the NpuModelManager."

### 53.3.2 Budget: multiple models within a weighted cap

`BudgetModelLoadingPolicy`
(`service/java/com/android/server/npumanager/BudgetModelLoadingPolicy.java`) is
the real arbiter. It assigns each model size a **weight** and allows concurrent
loads as long as the summed weight of loaded-and-pending models stays within a
maximum budget. The default weights map small models to 1, medium models to 2,
and large models to 4:

```java
// Source: service/java/com/android/server/npumanager/BudgetModelLoadingPolicy.java
private static final Map<Integer, Integer> DEFAULT_MODEL_WEIGHTS =
        Map.of(
                NPU_MODEL_SIZE_LESS_THAN_1GB, 1,
                NPU_MODEL_SIZE_BETWEEN_1GB_AND_2GB, 2,
                NPU_MODEL_SIZE_GREATER_THAN_2G, 4);
```

Both the per-size weights and the cap are configurable through the
`PersistableBundle` that the caller passes to `setPolicy()`. The bundle uses the
keys `NpuManager.KEY_MODEL_SIZE_WEIGHTS` and `NpuManager.KEY_MAX_BUDGET`.

When a new request exceeds the budget, the policy walks the *least important*
UIDs first (`getLeastImportantUids()`). Suppose the caller outranks a candidate
UID, or ties on importance with an older completion timestamp. Then the policy
asks loaded models of that UID to unload with `NPU_MODEL_UNLOAD_REASON_PREEMPTED`
and cancels pending requests. If the caller is outranked or completed more
recently, only `NPU_MODEL_PRIORITY_NORMAL` sends
`NPU_MODEL_UNLOAD_REASON_YIELD_IF_IDLE` (`BudgetModelLoadingPolicy.java:247-294`).
`OPPORTUNISTIC` and `BACKGROUND` requests stop there and receive `NOT_PRIORITIZED`.

If the caller cannot win enough budget, it gets `NOT_PRIORITIZED`. If the policy
asks models to unload for the caller, the caller gets `WAIT_FOR_UNLOAD`. When a
model finally unloads, `evaluateAndLoadHighestPriorityModels()` re-runs the
whole ranking and notifies the next winners.

Two tie-breakers deserve attention because they shape fairness. When two UIDs have
equal importance, the policy prefers the UID that did *not* complete work
recently. It tracks this in `mTimeUidLastCompleted`, and `handleWorkEnded()`
stamps that field. The policy also registers a binder death recipient for each
calling UID. This lets the policy reclaim the models of a crashed client and
re-evaluate the budget.

### 53.3.3 TurnTaking: exactly one model at a time

`TurnTakingModelLoadingPolicy`
(`service/java/com/android/server/npumanager/TurnTakingModelLoadingPolicy.java`)
is a thin subclass of the budget policy. It sets every size weight to 1 and the
maximum budget to 1. This subclass is the clearest demonstration of how general
the budget mechanism is.

```java
// Source: service/java/com/android/server/npumanager/TurnTakingModelLoadingPolicy.java
super(
        priorityManager,
        Map.of(
                NPU_MODEL_SIZE_LESS_THAN_1GB, 1,
                NPU_MODEL_SIZE_BETWEEN_1GB_AND_2GB, 1,
                NPU_MODEL_SIZE_GREATER_THAN_2G, 1),
        1);
```

Because the budget is 1 and every model costs 1, only a single model can be
resident at a time. The highest-priority UID holds the slot, and a
higher-importance UID preempts it. The budget policy's eviction and
re-evaluation logic does all the work.

The following diagram shows the admission decision for the budget and turn-taking
policies, end to end:

#### Budget and turn-taking admission flow

```mermaid
flowchart TB
    Req["canLoadModel(request)"] --> Fit{"weight fits in<br/>available budget?"}
    Fit -->|"yes"| Now["CAN_LOAD_NOW"]
    Fit -->|"no"| Scan["walk least-important UIDs"]
    Scan --> Win{"can free enough<br/>budget from lower<br/>or equal UIDs?"}
    Win -->|"no"| NotPrio["NOT_PRIORITIZED"]
    Win -->|"yes, models loaded"| Unload["ask those models to unload"]
    Unload --> Wait["WAIT_FOR_UNLOAD"]
    Wait --> Eval["on unload: evaluateAndLoadHighestPriorityModels()"]
    Eval --> Now
```

## 53.4 Priorities and the HAL Bridge

### 53.4.1 PriorityManager and the 0-1000 scale

The policies rank UIDs, but the raw priority numbers come from `PriorityManager`
(`service/java/com/android/server/npumanager/PriorityManager.java`). It listens to
`ActivityManager.OnUidImportanceListener` and maps process importance onto a
per-UID priority. The HAL parcelable `SchedulingConfig` defines the scale for
this priority. On this scale, `MIN_PRIORITY = 0` is the **highest** priority and
`MAX_PRIORITY = 1000` is the lowest.

`PriorityManager` pins `Process.SYSTEM_UID`, `Process.ROOT_UID`, and
system-service UIDs below `FIRST_APPLICATION_UID` to a static priority of `0`
(`SYSTEM_UID_PRIORITY` and `ROOT_UID_PRIORITY`,
`PriorityManager.java:66-67,378-398`). It treats an unknown UID as
`MAX_PRIORITY`. `PriorityManager` also implements
`PackageManagerInternal.IsolatedUidListener` (`PriorityManager.java:64,688-729`),
so isolated processes inherit their owner UID's `SchedulingConfig` and priority
updates.

The NDK buffer priority (0-1000, default 500) and the HAL `WorkInfo.jobPriority`
use the same scale. Because of this, the entire module follows one priority
convention, and 0 means "most important."

### 53.4.2 Feature and permission gating

`PriorityManager` also enforces platform access gating through `NpuPackageMonitor`
and `createPriorityInfo()` (`PriorityManager.java:243-277,548-555`). In Android
17 QPR2, the `npumanager_block_missing_feature` flag was removed. Two rules now
govern `SchedulingConfig.hasDirectAccess`:

- **SDK 37+ apps (`targetSdk >= Build.VERSION_CODES.CINNAMON_BUN`)**: When
  `USE_NPU` gating does not apply, `PriorityManager` blocks any app that omits
  `PackageManager.FEATURE_NEURAL_PROCESSING_UNIT` (`hasDirectAccess = false`,
  `PriorityManager.java:264-274`). This branch applies to SDK 37 apps, and to
  SDK 38+ apps when `npumanager_use_npu_permission` is disabled (such as in
  `cp4a`).
- **SDK 38+ apps (`targetSdk > Build.VERSION_CODES.CINNAMON_BUN`)**: When
  `com.android.npumanager.npumanager_use_npu_permission`
  (`flags/npumanager_flags.aconfig:53-59`) is enabled, `PriorityManager` requires
  `Manifest.permission.USE_NPU` (`PriorityManager.java:255-263,632-639`) instead
  of checking the hardware feature. That normal permission is allowed in Private
  Compute Core (`frameworks/base/core/res/AndroidManifest.xml:2089-2094`). In
  Android 17 QPR2, `npumanager_use_npu_permission` is `ENABLED` (`READ_WRITE`)
  in `trunk_staging` and not yet enabled in `cp4a`.

`PriorityManager.doesPackageUseNpu()` (`PriorityManager.java:614-619`) tracks
packages that declare either `USE_NPU` (when the flag is on) or
`FEATURE_NEURAL_PROCESSING_UNIT`.

### 53.4.3 The android.hardware.npu HAL v1 contract

The vendor side is a new AIDL HAL at
`hardware/interfaces/npu/aidl/android/hardware/npu/`, versioned as v1 (the frozen
snapshot lives under `aidl_api/android.hardware.npu/1/`). It is intentionally not
an "execute inference" interface. The HAL `README.md` notes that work still runs
through the vendor SDK. The HAL is purely about *priority and observation*.

`NpuManagerServiceImpl` connects to `IScheduling` (`IScheduling.aidl`) via
`ServiceManager.waitForDeclaredService(IScheduling.DESCRIPTOR + "/default")`. The
interface has three methods:

- `setSchedulingConfigs(SchedulingConfig[])` replaces the entire priority table.
- `updateSchedulingConfigs(SchedulingConfig[])` incrementally adds or updates
  entries.
- `setCallback(ISchedulingCallback)` registers the manager's observer.

`SchedulingConfig` (`SchedulingConfig.aidl`) carries the `uid`, its `priority`,
`hasDirectAccess`, and `canAttributeOtherUid` (whether an intermediary service may
submit work on another app's behalf). The NPU should make a *best effort* to run
lower-numbered priorities first.

The reverse direction is `ISchedulingCallback` (`ISchedulingCallback.aidl`), a
`oneway` interface the HAL calls to report NPU activity:

- `onWorkRequested(WorkInfo)`
- `onWorkStarted(WorkInfo, StartReason)` where `StartReason` is `INITIAL` or
  `RESUMED`
- `onWorkEnded(WorkInfo, EndReason)` where `EndReason` is one of
  `CANCELLED_USER`, `CANCELLED_SYSTEM`, `PAUSED`, `FAILED`, `COMPLETED`

The HAL debounces these events with `DEBOUNCE_DURATION_MS = 50`.

`WorkInfo` (`WorkInfo.aidl`) describes a unit of NPU work. It has an `id` that
increases monotonically. An optional `groupId` (a `Uuid`) links inferences that
belong to one larger effort. The parcelable also has the `uid` of the requester,
an `originalUid` for attributed work, and a `jobPriority`. The combined
`effectivePriority` is the UID priority plus the job priority, and it ranges up
to `MAX_PRIORITY * 2`.

In `NpuManagerServiceImpl`, `onWorkRequested` flows into
`PriorityManager.handleWorkRequested()`. This gives newly seen UIDs a priority.
`onWorkEnded` flows into the active policy's `handleWorkEnded()`. This lets the
budget policy stamp its fairness timestamps.

When a peer of equal priority waits, the policy can also ask the completed UID
to unload. The actual re-evaluation happens later, when the unload arrives
through `notifyModelUnloaded`. All three callbacks also forward `WorkInfo` to
registered `WorkStatusListener` clients via `dispatchWorkRequested()`,
`dispatchWorkStarted()`, and `dispatchWorkEnded()` (see 53.2.4).

The connection is self-healing. The service calls `linkToDeath` on the HAL binder
and reconnects in `ensureHalService()` if the vendor process dies.

The following diagram shows the control and observation loop between the service
and the HAL:

#### Priority and HAL work-callback sequence

```mermaid
sequenceDiagram
    participant AM as ActivityManager
    participant PM as PriorityManager
    participant HAL as IScheduling (vendor)
    participant CB as ISchedulingCallback
    participant Pol as NpuModelLoadingPolicy

    AM->>PM: onUidImportance(uid, importance)
    PM->>HAL: updateSchedulingConfigs([SchedulingConfig])
    HAL-->>CB: onWorkRequested(WorkInfo)
    CB->>PM: handleWorkRequested(WorkInfo)
    HAL-->>CB: onWorkStarted(WorkInfo, INITIAL)
    HAL-->>CB: onWorkEnded(WorkInfo, COMPLETED)
    CB->>Pol: handleWorkEnded(WorkInfo, COMPLETED)
    Pol->>Pol: stamp mTimeUidLastCompleted,<br/>maybe requestUnloadModel()
```

## 53.5 The Rust NDK and ANpuBuffer

### 53.5.1 The native allocation surface

Native AI runtimes (the kind that actually map model weights) use the C NDK. The
header `packages/modules/NpuManager/ndk/include/android/npumanager/buffer.h`
declares it. The opaque handle is `ANpuBuffer`. A runtime builds the request to
allocate one with an `ANpuManager_AllocRequest`.

The implementation behind this header is **Rust**. The file `ndk/Android.bp`
builds `libnpumanager_rust` (crate root `buffer_impl.rs`) and wraps it in the
shared library `libcom.android.npumanager.so`. This shared library ships inside
the APEX. Because `libandroid.so` may load before the APEX is ready, callers reach
the public entry points through a lazy `dlopen()` shim
(`ndk/npumanager_dlopen.h` / `.cpp`).

A runtime configures a request with these functions:

- `ANpuManager_AllocRequest_setDeviceNumber()` — which NPU (vendor-opaque, must
  be non-negative).
- `ANpuManager_AllocRequest_setBufferType()` — one of `ANPUBUFFER_TYPE_*`:
  `MODEL_EXECUTABLE`, `MODEL_WEIGHTS`, `CACHE`, `AUXILIARY` (input/output buffers
  use `AHardwareBuffer` instead).
- `ANpuManager_AllocRequest_setSize()`, `setBufferPriority()` (the 0-1000 scale,
  default `ANPUBUFFER_PRIORITY_DEFAULT = 500`), and
  `setProtectionFlags()` (default `PROT_READ`).
- `ANpuManager_AllocRequest_setFileSegmentToLoad()` — optionally a file fd plus
  offsets so the manager loads weights directly into the buffer.
- `setCookie()`, `setOnAlloc()`, `setOnPreempt()` — the callback wiring.

All entry points are `__INTRODUCED_IN(37)`. Allocation is asynchronous:
`ANpuManager_allocAsync()` takes a batch of requests and the results arrive on the
per-request `ANpuManager_AllocCallback`.

After allocation, the runtime uses `ANpuBuffer_map()` and `ANpuBuffer_unmap()` to
map and unmap the buffer. These functions are mmap-like, but the `prot` must be a
subset of the protection flags that stay fixed after allocation. The runtime can
call `ANpuBuffer_setPriority()` to adjust the buffer priority. It can call
`ANpuBuffer_loadAsync()` to stream a file segment in after allocation. The
runtime must release every buffer, even a preempted one, with `ANpuBuffer_free()`.

### 53.5.2 The buffer state machine

The Rust client (`ndk/npu_buffer_state.rs`) tracks each buffer through a small
state machine that mirrors the asynchronous service responses. A buffer starts in
**Allocating**. It becomes **Allocated** when the service returns its fd. It
becomes **Gone** if allocation fails.

The buffer moves to **Loading** during `ANpuBuffer_loadAsync()` and back to
**Allocated** on completion. A preemption can force the buffer to **Gone** at any
point. `NpuBufferState` encodes the transitions directly:

#### NDK buffer state transitions

```mermaid
stateDiagram-v2
    [*] --> Allocating : allocAsync
    Allocating --> Allocated : onGetBuffer with fd
    Allocating --> Gone : onGetBuffer error or preempt
    Allocated --> Loading : loadAsync
    Loading --> Allocated : onLoad
    Allocated --> Gone : onNotifyPreempted
    Loading --> Gone : onNotifyPreempted
    Gone --> [*] : ANpuBuffer_free
```

Preemption is the NDK's eviction signal: the service calls
`INpuAllocatorCallback.onNotifyPreempted()`, the client advances the buffer to
`Gone`, and the optional `ANpuManager_PreemptCallback` fires. After that, any
`ANpuBuffer_map()` fails with `errno == ENOENT`, because the kernel cleared the
underlying buffer (see 53.6).

### 53.5.3 The allocator binder path

Underneath the C API, the Rust client talks to the service through
`INpuAllocator` (`framework/java/android/npumanager/INpuAllocator.aidl`). The
client gets this interface from `INpuManagerService.createAllocator()`. The
client side (`ndk/npu_allocator_client.rs`) batches requests into `getBuffers()`,
checks `isSupported()`, and returns buffers with `putBuffers()`. The Rust client
adjusts a buffer's priority with `setPriority()` from
`ndk/npu_manager_delegate.rs`. It streams data with `loadFileSegmentToBuffer()`
from `ndk/npu_buffer_impl.rs`. The call goes through
`NpuAllocatorClient::load_async`.

Replies come back asynchronously on `INpuAllocatorCallback` (`onGetBuffer`,
`onLoad`, `onNotifyPreempted`). On the service side,
`NpuManagerServiceImpl.createAllocator()` (`NpuManagerServiceImpl.java:444-451`)
checks `Flags.memoryPreemptReuse()` (`flags/npumanager_flags.aconfig:29-35`,
enabled in `cp4a`). When enabled, it delegates to the Rust `INpuAllocator`
Binder service via `NpuMemoryManager.nativeCreateAllocator()`. When disabled, it
falls back to the legacy Java `NpuAllocator`
(`service/java/com/android/server/npumanager/NpuAllocator.java`).

### 53.5.4 The Rust INpuAllocator Binder service

In Android 17 QPR2, `NpuMemoryManager`
(`service/java/com/android/server/npumanager/NpuMemoryManager.java:26-35`) loads
`libnpumanager_service_jni` and exposes `nativeCreateAllocator(IBinder callback)`.
In `service/jni/com_android_server_npumanager_NpuMemoryManager.rs:27-36`, JNI
calls `create_npu_allocator_jobject()` (`service/jni/npu_allocator.rs:165-235`):

1. It validates `dma_heap_config::get()` and `WRAPFD_DRIVER` (`service/jni/buffer_entry.rs:52-53`).
2. It converts the Java callback `IBinder` with `AIBinder_fromJavaBinder` and
   `new_spibinder()` into a `Strong<dyn INpuAllocatorCallback>`.
3. It constructs `NpuAllocatorImpl::new(callback)`, wraps it in
   `BnNpuAllocator::new_binder()`, and returns a Java `IBinder` via
   `AIBinder_toJavaBinder()`.

`NpuAllocatorImpl` (`service/jni/npu_allocator.rs:68-162`) implements
`INpuAllocator` directly in Rust without hopping back to Java:

- `isSupported()` validates each `(deviceNumber, bufferType)` against the
  DMA-buf heap config via `heap_utils::get_heap_name()`.
- `getBuffers()` clones each request and dispatches `WorkItem::GetBuffer` to a
  per-client `WorkerThreadPool`.
- `loadFileSegmentToBuffer()` clones the `FileSegment` and dispatches
  `WorkItem::LoadFileSegment`.
- `putBuffers()` removes IDs from `AllocatorBufferRegistry`, dropping the
  `Arc<BufferEntry>` so the underlying `OwnedFd` closes immediately.
- `setPriority()` currently validates that the ID exists in
  `AllocatorBufferRegistry`; cross-client priority preemption and buffer reuse
  are not yet implemented (`service/jni/allocator_buffer_registry.rs:147-153`).

`WorkerThreadPool` (`service/jni/worker_thread_pool.rs:47-304`) spawns
`NUM_WORKER_THREADS` (`1`) worker thread per allocator (`NpuAlloc_<pid>_<idx>`)
fed by an unbounded `crossbeam_channel`. Each `WorkItem` holds a
`Weak<Mutex<AllocatorBufferRegistry>>` so queued tasks self-cancel if the client
allocator drops before execution. On drop, `WorkerThreadPool` closes the sender
channel and joins all worker threads.

`AllocatorBufferRegistry` (`service/jni/allocator_buffer_registry.rs:83-174`)
maps `appReqId` (`i64`) to immutable `Arc<BufferEntry>` handles. Slow
operations (`alloc_wrap_load` and `load`) run outside the registry `Mutex`,
locking only briefly to insert the new entry or clone its `Arc`.

#### Rust INpuAllocator service architecture

```mermaid
flowchart LR
    Java["NpuMemoryManager.nativeCreateAllocator()"] --> Bridge["create_npu_allocator_jobject()"]
    Bridge --> Impl["NpuAllocatorImpl<br/>(BnNpuAllocator)"]
    Impl -->|"send_work_item()"| Pool["WorkerThreadPool<br/>(NpuAlloc thread + crossbeam_channel)"]
    Pool -->|"Weak registry upgrade"| Reg["AllocatorBufferRegistry<br/>(Mutex HashMap)"]
    Reg -->|"Arc clone under lock; I/O outside"| Entry["BufferEntry<br/>(OwnedFd + wrapfd)"]
    Pool -->|"onGetBuffer() / onLoad()"| CB["INpuAllocatorCallback"]
```

## 53.6 libwrapfd and Buffer Protection

### 53.6.1 The /dev/wrapfd primitive

The buffers that the NPU Manager provides are not plain `dma_heap` allocations.
The NPU Manager *wraps* them so that the kernel can enforce how processes may map
them and who owns them. This is the job of `libwrapfd`
(`system/memory/libwrapfd`), a new Rust library and LLNDK shared library over a
new `/dev/wrapfd` kernel driver. The build file
`system/memory/libwrapfd/rust/Android.bp` defines the library as both a
`rust_library` (`libwrapfd_rust`) and a `cc_library_shared` (`libwrapfd`). The
library is also `apex_available` to `com.android.npumanager`.

`libwrapfd` takes an existing fd (a dma-buf, in this case) and returns a new
*wrapfd* that delegates to it but adds protection state. Opening the driver via
`WrapfdDriver::new()` (`system/memory/libwrapfd/rust/lib.rs:63-79`) opens
`/dev/wrapfd` and probes ioctl compatibility by passing an invalid `-1` fd to
`wrap_optional_fd(None, libc::PROT_READ)`. A compatible driver fails with
`EBADF`, while a UAPI mismatch returns `ENOTTY`, which `WrapfdDriver::new()`
remaps to `ENOTSUP`.

The core operation is `WrapfdDriver::wrap(fd, prot)`
(`system/memory/libwrapfd/rust/lib.rs:87-89`). It pins the wrapped fd to a
protection mask of `PROT_NONE` or a combination of `PROT_READ` and
`PROT_WRITE`. From then on, the kernel constrains how processes can map the
buffer. More operations include:

- `acquire_ownership()` / `release_ownership()` — exclusive ownership while the
  owner mutates the buffer; the RAII `WrapfdOwnershipGuard` releases on drop.
- `load(wrapfd, file, file_offset, buf_offset, len)` — copy a file segment into
  the buffer by DMA; requires ownership and page-aligned offsets.
- `rewrap(prot)` — move the underlying buffer into a new wrap with a different
  protection mask.
- `allow_guests()` / `prohibit_guests()` — control whether non-owner processes
  may map the buffer.
- `empty()` — free the wrapped buffer; this is what makes a preempted buffer's
  subsequent maps fail.

The header `system/memory/libwrapfd/rust/include/wrapfd.h` documents the C
surface and the `WrapfdState` enum (`EMPTY`, `RDONLY`, `RDWR`) that
`wrapfd_get_state()` reports.

### 53.6.2 Allocate, wrap, load, and error propagation

In the Rust `INpuAllocator` path, `buffer_entry.rs` (`service/jni/buffer_entry.rs:61-185`)
ties the DMA-buf heap, `libwrapfd`, and the buffer type together (with
`service/jni/com_android_server_npumanager_NpuAllocator.rs` serving the legacy
Java `NpuAllocator` fallback). The sequence for one buffer (`alloc_wrapped_buf`
and `BufferEntry::new`) is:

1. Pick a DMA-buf heap by `(deviceNumber, bufferType)` from the device DMA-buf
   heap config (`heap_utils::get_heap_name()`). This lets different NPUs and
   buffer types map to different heaps.
2. Allocate on that heap with `BufferAllocator::alloc_with_name()`. The Rust
   pool names the buffer `npu_buf_<appReqId>` (the legacy Java path uses
   `npubuf-<pid>-<appReqId>`).
3. Call `WrapfdDriver::wrap()` on the dma-buf with the request's protection flags.
4. If the app requested a file segment, take ownership with
   `WrapfdOwnershipGuard`. Call `wrapfd::load()` to copy the weights in by DMA.
   Then release ownership.
5. Return the *wrapfd* (not the raw dma-buf) to the client, which receives it via
   `onGetBuffer()`.

Because the wrapfd carries the protection state in the kernel, the app can map the
weights read-only. The manager can still revoke them: on preemption, it empties
the wrap. The app and the service do not need to trust each other's userspace.

The shared `WRAPFD_DRIVER` static (`LazyLock<nix::Result<WrapfdDriver>>` in
`service/jni/buffer_entry.rs:52-53`) caches initialization and preserves the
exact `nix::errno::Errno`. In Android 17 QPR2, both allocator creation paths
propagate that `errno` to callers instead of masking it as
`UnsupportedOperationException`. `create_npu_allocator_jobject()`
(`service/jni/npu_allocator.rs:178-185`) and the legacy `NpuAllocator`
constructor (`NpuAllocator.java:57-63` via `nativeInitWrapfdDriver()`) both throw
`ServiceSpecificException` carrying the `errno`. On the NDK side,
`NpuManagerDelegate::get_instance()` (`ndk/npu_manager_delegate.rs:65-68`) maps
that Binder error via `status_to_errno()`, so `ANpuManager_isSupported()` and
`ANpuManager_allocAsync()` surface the underlying `errno` (such as `ENOENT` or
`ENOTSUP`).

#### Buffer allocation, wrapping, and load flow

```mermaid
flowchart TB
    Get["getBuffers(request)"] --> Heap["get_heap_name(deviceNumber, bufferType)"]
    Heap --> AllocBuf["BufferAllocator::alloc_with_name() on /dev/dma_heap"]
    AllocBuf --> WrapBuf["WrapfdDriver::wrap(dmabuf, protectionFlags)"]
    WrapBuf --> LoadQ{"fileSegmentToLoad set?"}
    LoadQ -->|"yes"| Own["WrapfdOwnershipGuard then wrapfd::load()"]
    LoadQ -->|"no"| Reply
    Own --> Reply["onGetBuffer(appReqId, wrapfd)"]
```

## 53.7 CTS Testing and LiteRT Externalization

In Android 17 QPR2, `external/tensorflow` removes
`tensorflow/lite/experimental/litert` (moved upstream to
`google-ai-edge/litert`). To keep end-to-end NPU inference tests self-contained,
CTS `DelegateApp`
(`packages/modules/NpuManager/tests/cts/DelegateApp/jni/Android.bp:83-197`) builds
a `libLiteRt_client` shared library. Its source list under
`include/litert_cc_sdk/` matches `litert_cc_sdk_srcs.txt`.

On `android_arm64`, `DelegateApp` packages the prebuilt `libLiteRt.so`
(`libLiteRt_testing`) alongside `libLiteRt_client` and links both into
`librunmodelwithlitertjni`. In `MainActivity.java:108-137`, LiteRT initializes
only when `ACTION_TRIGGER_LITERT_INIT` arrives and inference requests set
`useLiteRt`. Legacy NNAPI inference tests (`useNnapi`) skip LiteRT
initialization completely.

For deterministic CTS and Mobly runs, `NpuManagerServiceImpl` also exposes a
`reset` shell command (`NpuManagerServiceImpl.java:470`) to clear active policy
requests and re-initialize `PriorityManager` between test cases.

## 53.8 Try It

These commands exercise the module on a device or emulator. Confirm that
`RELEASE_NPUMANAGER_MODULE` and `npumanager_enabled` are active. The service is
reachable as `npu`.

- Confirm that the service appears in the service list and check the APEX:

  ```bash
  adb shell service list | grep npu
  adb shell ls /apex/com.android.npumanager
  ```

- Inspect the live policy, requests, and priority table with `info`:

  ```bash
  adb shell cmd npu info
  ```

- Switch admission-control policies at runtime, or reset state between tests:

  ```bash
  adb shell cmd npu set-turn-taking-policy
  adb shell cmd npu set-budget-policy
  adb shell cmd npu set-status-quo-policy
  adb shell cmd npu reset
  ```

- Disable and re-enable priority updates to the HAL as root:

  ```bash
  adb root
  adb shell cmd npu disable
  adb shell cmd npu enable
  ```

- Check whether a device advertises the NPU HAL and feature:

  ```bash
  adb shell dumpsys package | grep android.hardware.npu
  adb shell pm list features | grep android.hardware.npu
  ```

- Read the frozen v1 HAL interface for vendor requirements:

  ```bash
  ls hardware/interfaces/npu/aidl/aidl_api/android.hardware.npu/1/
  ```

## Summary

- Android 17 adds the **NPU Manager**, a mainline APEX
  (`com.android.npumanager`) gated by `RELEASE_NPUMANAGER_MODULE` and
  `npumanager_enabled` (in `SystemServer` and platform declarations). Android 17
  QPR2 removed `@FlaggedApi(Flags.FLAG_NPUMANAGER_ENABLED)` from
  `packages/modules/NpuManager/framework` and deleted
  `npumanager_block_missing_feature`.
- Apps use `@SystemApi` `NpuManager` (`Context.NPU_SERVICE`) to request model
  loads. The asynchronous protocol adds `NPU_MODEL_PRIORITY_OPPORTUNISTIC` (100)
  and deprecates single-argument `onRequestUnloadModel(ModelLoadRequest)` in
  favor of the two-argument overload with an unload reason.
- `@SystemApi` `WorkStatusListener` and `WorkInfo` (gated by
  `work_status_listener`) expose HAL `onWorkRequested`, `onWorkStarted`, and
  `onWorkEnded` callbacks to privileged callers.
- Admission control is pluggable (`StatusQuo`, `Budget`, `TurnTaking`), and
  `default_policy_config` lets overlays configure the startup policy via
  `config_defaultNpuModelLoadingPolicy`.
- `PriorityManager` maps `ActivityManager` importance onto the 0-1000 scale (0
  = highest, including system/root UIDs at 0) and tracks isolated UIDs. When
  `npumanager_use_npu_permission` is enabled, it gates SDK 38+ apps on
  `Manifest.permission.USE_NPU`. Otherwise, it blocks SDK 37+ apps omitting
  `FEATURE_NEURAL_PROCESSING_UNIT`.
- A Rust NDK (`ANpuBuffer`, `ANpuManager_AllocRequest`) talks to `INpuAllocator`.
  Behind `memory_preempt_reuse` (enabled in `cp4a`), `NpuMemoryManager.nativeCreateAllocator()`
  creates a Rust `NpuAllocatorImpl` Binder service backed by `WorkerThreadPool`
  and `AllocatorBufferRegistry`.
- `libwrapfd` probes `/dev/wrapfd` ioctl compatibility (`ENOTSUP` on UAPI
  mismatch) and propagates initialization `errno` through
  `ServiceSpecificException` to native callers.
- CTS `DelegateApp` builds `libLiteRt_client` and packages prebuilt
  `libLiteRt.so` (`libLiteRt_testing`) after LiteRT moved out of
  `external/tensorflow`, skipping LiteRT setup for legacy NNAPI tests.

### Key Source Files Reference

| File | Purpose |
|------|---------|
| `packages/modules/NpuManager/apex/Android.bp` | APEX `com.android.npumanager`, classpath fragments, and `npumanager-module-sdk` |
| `packages/modules/NpuManager/flags/npumanager_flags.aconfig` | Exported and internal NPU Manager flags (`work_status_listener`, `memory_preempt_reuse`, `npumanager_use_npu_permission`, `opportunistic_priority`, `default_policy_config`) |
| `packages/modules/NpuManager/framework/java/android/npumanager/NpuManager.java` | `@SystemApi` client, admission and work-status constants, listener registration |
| `packages/modules/NpuManager/framework/java/android/npumanager/ModelLoadRequestCallback.java` | Two-arg `onRequestUnloadModel` with reason and deprecated single-arg overload |
| `packages/modules/NpuManager/framework/java/android/npumanager/WorkStatusListener.java` | `@SystemApi` work lifecycle callbacks (`onWorkRequested`, `onWorkStarted`, `onWorkEnded`) |
| `packages/modules/NpuManager/framework/java/android/npumanager/WorkInfo.java` | `@SystemApi` parcelable work metadata (`getId`, `getGroupId`, `getUid`, `getOriginalUid`) |
| `packages/modules/NpuManager/framework/java/android/npumanager/INpuManagerService.aidl` | Binder contract for admission control, `createAllocator`, and work listeners |
| `packages/modules/NpuManager/framework/java/android/npumanager/INpuAllocator.aidl` | Binder interface for the buffer allocator |
| `packages/modules/NpuManager/service/java/com/android/server/npumanager/NpuManagerServiceImpl.java` | Service implementation, HAL connection, work-listener dispatch, shell commands |
| `packages/modules/NpuManager/service/java/com/android/server/npumanager/NpuMemoryManager.java` | JNI bridge `nativeCreateAllocator()` for the Rust `INpuAllocator` service |
| `packages/modules/NpuManager/service/java/com/android/server/npumanager/BudgetModelLoadingPolicy.java` | Weighted-budget admission, `YIELD_IF_IDLE`, and eviction |
| `packages/modules/NpuManager/service/java/com/android/server/npumanager/TurnTakingModelLoadingPolicy.java` | One-model-at-a-time policy (budget 1) |
| `packages/modules/NpuManager/service/java/com/android/server/npumanager/PriorityManager.java` | UID priority mapping, isolated UIDs, feature and `USE_NPU` gating |
| `packages/modules/NpuManager/service/java/com/android/server/npumanager/NpuAllocator.java` | Legacy Java allocator fallback when `memory_preempt_reuse` is disabled |
| `packages/modules/NpuManager/service/jni/npu_allocator.rs` | Rust `NpuAllocatorImpl` Binder service (`INpuAllocator`) and JNI factory |
| `packages/modules/NpuManager/service/jni/worker_thread_pool.rs` | Background `WorkerThreadPool` with weak-registry task self-cancellation |
| `packages/modules/NpuManager/service/jni/allocator_buffer_registry.rs` | `AllocatorBufferRegistry` mapping request IDs to `Arc<BufferEntry>` |
| `packages/modules/NpuManager/service/jni/buffer_entry.rs` | `WRAPFD_DRIVER`, DMA-buf allocation, `wrapfd::wrap`, and `wrapfd::load` |
| `packages/modules/NpuManager/ndk/include/android/npumanager/buffer.h` | C NDK: `ANpuBuffer`, `ANpuManager_AllocRequest` |
| `packages/modules/NpuManager/ndk/npu_buffer_state.rs` | State machine for NDK buffers |
| `packages/modules/NpuManager/tests/cts/DelegateApp/jni/Android.bp` | CTS `DelegateApp` `libLiteRt_client` and prebuilt `libLiteRt_testing` build |
| `hardware/interfaces/npu/aidl/android/hardware/npu/IScheduling.aidl` | NPU HAL v1: priority push and callback registration |
| `hardware/interfaces/npu/aidl/android/hardware/npu/WorkInfo.aidl` | HAL work descriptor (priorities, attribution) |
| `system/memory/libwrapfd/rust/lib.rs` | `/dev/wrapfd` wrapper: ioctl compatibility probe, `wrap`, ownership, `load`, `empty` |
| `system/memory/libwrapfd/rust/include/wrapfd.h` | `libwrapfd` C and LLNDK surface, and `WrapfdState` |
