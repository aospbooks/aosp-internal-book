# Chapter 51: AI, AppFunctions, and Computer Control

Android has evolved from a platform that merely _runs_ apps into one that
_understands_ them. A constellation of on-device intelligence services now
connects user intent to app behavior.

The **AppFunctions** framework lets assistants invoke arbitrary app
functionality through a typed RPC contract. **Computer Control** gives AI agents
a virtual display they can tap, swipe, and screenshot. **OnDeviceIntelligence**
runs large ML models -- LLMs and other generative or large inference workloads
-- in an isolated sandbox. **NNAPI** exposes hardware accelerators to any native
workload. Together with AppSearch, Content Capture, AdServices, and Federated
Learning, these subsystems form Android's AI nervous system.

This chapter traces every layer. It starts at the public SDK class and goes down
through AIDL interfaces. It continues into the system\_server service
implementation and out to the sandboxed or HAL process on the far side. Real source files in the
current AOSP tree back every code path.

---

## 51.1 AOSP AI Landscape

Before examining any single framework in detail, it helps to see the entire
AI / ML surface of AOSP at a glance. The following diagram maps the major
subsystems, the process boundaries they cross, and the data flows that connect
them.

```mermaid
graph TB
    subgraph "App Process"
        APP[Third-Party / System App]
        AFM[AppFunctionManager]
        ODIM[OnDeviceIntelligenceManager]
        NNAPI_C["NNAPI C API"]
        CCExt[ComputerControlExtensions]
        ASM[AppSearchManager]
        TCM[TextClassifierManager]
        CCM[ContentCaptureManager]
        APM[AppPredictionManager]
        TM[TopicsManager]
    end

    subgraph "system_server"
        AFMS[AppFunctionManagerServiceImpl]
        ODIMS[OnDeviceIntelligenceManagerService]
        VDM[VirtualDeviceManager]
        CCS_SVC[ComputerControlSession Service]
        CCAS[ContentCaptureManagerService]
        TCMS[TextClassificationManagerService]
        APMS[AppPredictionManagerService]
    end

    subgraph "Target App Process"
        AFS[AppFunctionService]
    end

    subgraph "Isolated / Sandboxed Process"
        ODSIS[OnDeviceSandboxedInferenceService]
        ITS[IsolatedTrainingService]
    end

    subgraph "HAL / Driver Process"
        NNHAL["NNAPI HAL (IDevice)"]
        ACCEL["GPU / DSP / NPU"]
    end

    subgraph "Mainline Modules"
        APS["AppSearch Module"]
        NNM["NeuralNetworks Module"]
        ODP["OnDevicePersonalization Module"]
        ADS["AdServices Module"]
    end

    APP --> AFM
    APP --> ODIM
    APP --> NNAPI_C
    APP --> CCExt
    APP --> ASM
    APP --> TCM
    APP --> CCM
    APP --> APM
    APP --> TM

    AFM -- "Binder IPC" --> AFMS
    AFMS -- "bindService" --> AFS
    ODIM -- "Binder IPC" --> ODIMS
    ODIMS -- "isolated bind" --> ODSIS
    CCExt -- "Binder IPC" --> VDM
    VDM --> CCS_SVC
    CCM -- "Binder IPC" --> CCAS
    TCM -- "Binder IPC" --> TCMS
    APM -- "Binder IPC" --> APMS
    ASM -- "Binder IPC" --> APS

    NNAPI_C --> NNM
    NNM --> NNHAL
    NNHAL --> ACCEL

    ODP --> ITS
    ADS --> TM
```

### 51.1.1 Taxonomy of AOSP Intelligence Subsystems

| Subsystem | API Level | Module? | Purpose |
|-----------|-----------|---------|---------|
| **AppFunctions** | 16 (introduced), 17 QPR2 | No (framework) | Typed cross-app function invocation, runtime registration, safety evaluation |
| **Computer Control** | 16+ | No (framework + extensions lib) | AI-driven UI automation via virtual display |
| **OnDeviceIntelligence** | 15+ | NeuralNetworks module | Sandboxed LLM / ML inference and Gateway sessions |
| **NNAPI** | 8.1+ (HAL dropped 17 QPR2) | NeuralNetworks module | Hardware-accelerated neural network inference (legacy C path) |
| **AppSearch** | 12+ | AppSearch module | On-device full-text search, indexing, and isolated VM storage |
| **Content Capture** | 10+ | No (framework) | Real-time UI structure capture for intelligence |
| **TextClassifier** | 8.0+ | No (framework) | Entity recognition, language detection |
| **AppPrediction** | 10+ | No (framework) | Usage-based app ranking |
| **OnDevicePersonalization** | 14+ (deprecated 17) | ODP module | Federated compute, isolated training |
| **AdServices** | 13+ (deprecated 17 QPR2) | AdServices module | Privacy-preserving ad targeting (on-device execution torn down) |

### 51.1.2 Cross-Cutting Design Themes

Several architectural themes recur across every AI subsystem:

1. **Process isolation.** Intelligence services run in isolated or sandboxed
   processes. `OnDeviceSandboxedInferenceService` declares
   `android:isolatedProcess="true"`. `IsolatedTrainingService` loads TFLite in
   a separate process. Even `ComputerControlSession` operates through a virtual
   display that is separate from the default display.

2. **Typed contracts over open-ended Bundles.** AppFunctions uses
   `GenericDocument` (from AppSearch) as its parameter wire format. ODI uses
   `PersistableBundle` for feature/request metadata. Both encourage
   SDK-level typed wrappers.

3. **AppSearch as the universal metadata store.** App function metadata, app
   prediction data, and content capture intelligence all converge on AppSearch
   for indexing and discovery.

4. **Permission-gated access with allowlisting.** AppFunctions gates execution
   behind `EXECUTE_APP_FUNCTIONS` (or `EXECUTE_APP_FUNCTIONS_SYSTEM`) plus a
   signed agent allowlist served by the platform `AllowlistManager`
   (`frameworks/base/core/java/android/os/allowlist/AllowlistManager.java`).
   Computer Control requires `ACCESS_COMPUTER_CONTROL`. ODI requires
   `USE_ON_DEVICE_INTELLIGENCE`. AdServices requires
   `ACCESS_ADSERVICES_TOPICS`.

5. **Cancellation propagation.** Nearly every asynchronous API passes an
   `ICancellationSignal` transport across the Binder boundary, allowing the
   caller to abort long-running inference or function execution.

---

## 51.2 AppFunctions Framework

The AppFunctions framework, introduced as a beta feature in Android 16, reaches
broad availability in Android 17. It provides a standardized mechanism for AI
assistants (agents) to discover and invoke functionality exposed by arbitrary
apps (targets). An assistant can say "save XYZ into my notes". The framework
routes the request to the appropriate `AppFunctionService` implementation.
The assistant has no compile-time dependency on the note-taking
app.

Android 17 grows the framework well beyond the original static, manifest-only
model. The headline additions, each detailed later in this chapter, are:

- **Runtime (dynamic) function registration**: an app can register an
  `AppFunction` callback at runtime from an `Activity` or `Service`. The app
  does not declare a separate `AppFunctionService` component (`registerAppFunction`,
  guarded by `FLAG_ENABLE_DYNAMIC_APP_FUNCTIONS`).
- **First-class discovery, state, and observation APIs** moved onto
  `AppFunctionManager`: `searchAppFunctions`, `getAppFunctionStates`,
  `getAppFunctionActivityStates`, and `observeAppFunctions`.
- **An access-management framework**: in Android 17 QPR2, per-(interactor, target)
  access control moves to `AppInteractionManager` and `AppInteractionManagerService`
  (`MANAGE_APP_INTERACTION_ACCESS`). The platform `AllowlistManager` serves the signed
  agent allowlist, not a `DeviceConfig` string.
- **Safety evaluation and caller restrictions (Android 17 QPR2)**:
  `AppFunctionSafetyEvaluationHelper` evaluates requests and responses through
  `SafetyEvaluatorManagerService` when configured. Functions can also declare
  `AppFunctionStaticMetadata.accessLevel` (`self`, `system`, or `androidTrusted`).
- **New permissions**: `DISCOVER_APP_FUNCTIONS` (discovery without execution)
  and `EXECUTE_APP_FUNCTIONS_SYSTEM` (privileged system agents that bypass the
  allowlist), alongside the original `EXECUTE_APP_FUNCTIONS`.

**Source tree overview (Android 17):**

```
frameworks/base/core/java/android/app/appfunctions/
    AppFunctionManager.java              -- Client-side system service
    AppFunctionService.java              -- Abstract base for static target apps
    AppFunction.java                     -- Runtime function callback interface
    RegisterAppFunctionRequest.java      -- Runtime registration request
    ExecuteAppFunctionRequest.java       -- Request parcelable
    ExecuteAppFunctionResponse.java      -- Response parcelable
    AppFunctionException.java            -- Typed error hierarchy
    AppFunctionMetadata.java             -- Static + runtime function metadata (with accessLevel)
    AppFunctionName.java                 -- (package, identifier) function name
    AppFunctionState.java                -- Runtime enabled/visibility state
    AppFunctionActivityId.java           -- Activity-scoped function key
    AppFunctionSearchSpec.java           -- Discovery query spec
    AppFunctionObserver.java             -- Change-observation callback
    IAppFunctionManager.aidl             -- System server AIDL
    IAppFunctionService.aidl             -- Static target app AIDL (oneway)
    IAppFunctionExecutor.aidl            -- Runtime executor AIDL
    IExecuteAppFunctionCallback.aidl     -- Async result callback
    ICancellationCallback.aidl           -- Cancellation transport
    ...
frameworks/base/core/java/android/app/
    AppInteractionManager.java           -- Unified App Interaction access control & sessions
    AppInteractionSession.java           -- Active interaction session handle
    IAppInteractionManager.aidl          -- AppInteractionManagerService AIDL
frameworks/base/services/appfunctions/
    java/com/android/server/appfunctions/
        AppFunctionManagerService.java                -- SystemService wrapper
        AppFunctionManagerServiceImpl.java            -- IAppFunctionManager.Stub
        RemoteServiceCallerImpl.java                  -- Service binding logic
        CallerValidatorImpl.java                      -- Permission, accessLevel + allowlist checks
        MetadataSyncAdapter.java                      -- AppSearch metadata sync
        AppFunctionsLoggerWrapper.java                -- Statsd interaction logging
        allowlist/SystemAppFunctionAllowlistReader.java  -- AllowlistManager-backed reader
        dynamic/MultiUserDynamicAppFunctionRegistry.java -- Runtime registrations
        reader/AppFunctionMetadataReader.java         -- Static + dynamic metadata reads
        observer/AppFunctionMetadataObserver.java     -- AppSearch change observers
        safety/AppFunctionSafetyEvaluationHelper.java -- Pre-request & post-response safety hooks
        ...
frameworks/base/services/appinteraction/java/com/android/server/appinteraction/
    AppInteractionManagerService.java                 -- SystemService for access + sessions
frameworks/base/services/permission/java/com/android/server/permission/access/appinteraction/
    AppInteractionAccessService.kt                    -- Persists (interactor, target) access state
```

### 51.2.1 Architecture Overview

```mermaid
sequenceDiagram
    participant Agent as Agent App
    participant AFM as AppFunctionManager
    participant SS as system_server (AppFunctionManagerServiceImpl)
    participant AFS as Target App (AppFunctionService)

    Agent->>AFM: executeAppFunction(request, callback)
    AFM->>SS: IAppFunctionManager.executeAppFunction(aidlRequest, callback)
    Note over SS: Validate permissions, Check agent allowlist, Check enabled state
    SS->>AFS: bindService(ACTION AppFunctionService)
    SS->>AFS: IAppFunctionService.executeAppFunction(request, callingPackage, signingInfo, cancellationCallback, resultCallback)
    AFS-->>AFS: onExecuteFunction(request, callingPackage, signingInfo, cancellationSignal, outcomeReceiver)
    AFS->>SS: IExecuteAppFunctionCallback.onSuccess(response)
    SS->>AFM: IExecuteAppFunctionCallback.onSuccess(response)
    AFM->>Agent: OutcomeReceiver.onResult(response)
```

### 51.2.2 The Client: AppFunctionManager

`AppFunctionManager` is registered as a system service under
`Context.APP_FUNCTION_SERVICE`:

```java
// frameworks/base/core/java/android/app/appfunctions/AppFunctionManager.java

@SystemService(Context.APP_FUNCTION_SERVICE)
public final class AppFunctionManager {
```

The primary API is `executeAppFunction()`, which takes four parameters (with an
Android 17 QPR2 overload that also accepts an `AppInteractionSession` under
`FLAG_APP_INTERACTION_ACCESS_CONTROL_ENABLED`). An app may also execute its own
functions with no permission:

```java
// frameworks/base/core/java/android/app/appfunctions/AppFunctionManager.java

@RequiresPermission(
        anyOf = {
            Manifest.permission.EXECUTE_APP_FUNCTIONS,
            Manifest.permission.EXECUTE_APP_FUNCTIONS_SYSTEM
        },
        conditional = true)
@UserHandleAware
public void executeAppFunction(
        @NonNull ExecuteAppFunctionRequest request,
        @NonNull @CallbackExecutor Executor executor,
        @NonNull CancellationSignal cancellationSignal,
        @NonNull OutcomeReceiver<ExecuteAppFunctionResponse, AppFunctionException> callback) {
```

Internally, the manager wraps the public request into an
`ExecuteAppFunctionAidlRequest` that adds caller identity and timing:

```java
ExecuteAppFunctionAidlRequest aidlRequest =
        new ExecuteAppFunctionAidlRequest(
                request,
                mContext.getUser(),
                mContext.getPackageName(),
                /* requestTime= */ SystemClock.elapsedRealtime(),
                /* requestWallTime= */ System.currentTimeMillis());
```

The Binder call returns an `ICancellationSignal` transport that is
wired back to the caller's `CancellationSignal`:

```java
ICancellationSignal cancellationTransport =
        mService.executeAppFunction(
                aidlRequest,
                new IExecuteAppFunctionCallback.Stub() {
                    @Override
                    public void onSuccess(ExecuteAppFunctionResponse result) {
                        executor.execute(() -> callback.onResult(result));
                    }
                    @Override
                    public void onError(AppFunctionException exception) {
                        executor.execute(() -> callback.onError(exception));
                    }
                });
if (cancellationTransport != null) {
    cancellationSignal.setRemote(cancellationTransport);
}
```

### 51.2.3 Enabled State Management

Each app function has a tri-state lifecycle:

| Constant | Value | Meaning |
|----------|-------|---------|
| `APP_FUNCTION_STATE_DEFAULT` | 0 | Reset to the default (typically enabled) |
| `APP_FUNCTION_STATE_ENABLED` | 1 | Explicitly enabled |
| `APP_FUNCTION_STATE_DISABLED` | 2 | Explicitly disabled |

Apps control their own functions via `setAppFunctionEnabled()`:

```java
// frameworks/base/core/java/android/app/appfunctions/AppFunctionManager.java

@UserHandleAware
public void setAppFunctionEnabled(
        @NonNull String functionIdentifier,
        @EnabledState int newEnabledState,
        @NonNull Executor executor,
        @NonNull OutcomeReceiver<Void, Exception> callback) {
```

The enabled state is persisted in AppSearch as an
`AppFunctionRuntimeMetadata` document, which is separate from the
`AppFunctionStaticMetadata` that describes the function's schema.

`setAppFunctionEnabled` applies **only** to functions backed by a static
`AppFunctionService` component. Runtime functions registered via
`registerAppFunction` (51.12.1) are enabled exactly while their registration is
live. Their enabled state is governed by `registerAppFunction` /
`AppFunctionRegistration.unregister`, not by this method. A call to this
method for a runtime-registered function throws `IllegalArgumentException`.

Android 17 also exposes the full runtime state, not just the enabled bit. The
`AppFunctionState` parcelable
(`frameworks/base/core/java/android/app/appfunctions/AppFunctionState.java`)
carries the function's `AppFunctionName`, `isEnabled`, and visibility, and is
read in bulk through `AppFunctionManager.getAppFunctionStates(...)` (see 51.12.2).

### 51.2.4 Access Control Model

The AppFunctions access model operates on three levels:

```mermaid
graph TD
    A[Permission Check] --> B{Has EXECUTE_APP_FUNCTIONS?}
    B -->|No| C[ERROR_DENIED]
    B -->|Yes| D{Agent in allowlist?}
    D -->|No| E[CAN_EXECUTE_APP_FUNCTIONS_DENIED_NOT_ALLOWLISTED]
    D -->|Yes| F["AppInteractionManagerInternal<br/>checkAccess"]
    F -->|User or pre-granted| H["ACCESS_ALLOWED<br/>(Execute function)"]
    F -->|Needs consent| I["ACCESS_REQUESTABLE<br/>(Prompt or ERROR_DENIED)"]
    F -->|Permanently denied| J["ACCESS_DENIED<br/>(ERROR_DENIED)"]
```

Access flags are a bitmask stored per (interactor, target) pair. In Android 17
QPR2, those flags and management APIs moved from `AppFunctionManager` onto
`AppInteractionManager` (`frameworks/base/core/java/android/app/AppInteractionManager.java`),
gated by `FLAG_APP_INTERACTION_ACCESS_CONTROL_ENABLED`:

| Flag | Value | Meaning |
|------|-------|---------|
| `ACCESS_FLAG_OTHER_GRANTED` | `1` | Granted via ADB or another mechanism |
| `ACCESS_FLAG_OTHER_REVOKED` | `1 << 1` | Revoked via ADB or self-revoke |
| `ACCESS_FLAG_UPGRADE_GRANTED` | `1 << 2` | Granted as part of a system upgrade |
| `ACCESS_FLAG_COMPAT_GRANTED` | `1 << 3` | Granted for compatibility before user consent |
| `ACCESS_FLAG_USER_GRANTED` | `1 << 4` | User explicitly granted via UI |
| `ACCESS_FLAG_USER_REVOKED` | `1 << 5` | User explicitly revoked via UI (overrides `PREGRANTED`) |
| `ACCESS_FLAG_ONE_TIME` | `1 << 6` | Granted for a single session only |
| `ACCESS_FLAG_UNREQUESTABLE` | `1 << 7` | Access cannot be requested from the user |
| `ACCESS_FLAG_PREGRANTED` | `1 << 8` | System pre-granted the access |

In Android 17 the agent allowlist is no longer a `DeviceConfig` string. It is
served by the platform `AllowlistManager`
(`frameworks/base/core/java/android/os/allowlist/AllowlistManager.java`). It
maps a signed agent package to the set of target packages it
may access. A `SignedPackage` is keyed by package name plus certificate digest,
with a wildcard target for "all targets". The AppFunctions service reads it through
`SystemAppFunctionAllowlistReader`
(`frameworks/base/services/appfunctions/.../allowlist/SystemAppFunctionAllowlistReader.java`),
which caches per-agent `AllowlistEntry` records in an `ArrayMap`:

```java
// frameworks/base/services/appfunctions/.../allowlist/SystemAppFunctionAllowlistReader.java

public class SystemAppFunctionAllowlistReader implements AppFunctionAllowlistReader {
    private ArrayMap<SignedPackage, AllowlistEntry> mCache = null;
    private final AllowlistManager mAllowlistManager;

    @Override
    public CompletableFuture<Boolean> isAllowlisted(
            @NonNull String agentPackageName, @NonNull String targetPackageName, int userId) { ... }
}
```

`CallerValidatorImpl` checks both the runtime permission and this allowlist
before any execution proceeds. An agent holding `EXECUTE_APP_FUNCTIONS_SYSTEM`
is treated as a privileged system agent and skips the allowlist entirely.
Agents that hold only `EXECUTE_APP_FUNCTIONS` must be allowlisted for the target.

### 51.2.5 The AIDL Interfaces

The framework defines two AIDL interfaces -- one facing the client, one facing
the target app.

**IAppFunctionManager** (client-to-system\_server). In Android 17 it carries
execution, discovery, observation, enabled-state, and runtime registration
calls. In Android 17 QPR2, the access-management methods moved off
`IAppFunctionManager` onto `IAppInteractionManager.aidl` (51.12.7):

```
// frameworks/base/core/java/android/app/appfunctions/IAppFunctionManager.aidl

interface IAppFunctionManager {
    ICancellationSignal executeAppFunction(
        in ExecuteAppFunctionAidlRequest request,
        in IExecuteAppFunctionCallback callback);

    // Discovery and observation
    void observeAppFunctions(
        in AppFunctionAidlSearchSpec aidlSearchSpec,
        in IObserveAppFunctionChangesCallback callback);
    void unregisterAppFunctionObserver(
        in String callingPackage, in UserHandle userHandle,
        in IObserveAppFunctionChangesCallback callback);
    void getAppFunctionStates(
        in List<AppFunctionName> appFunctionNames,
        in String callingPackageName, int targetUserId,
        in IGetAppFunctionStatesCallback callback);
    void getAppFunctionActivityStates(
        in List<AppFunctionActivityId> activityIds,
        in String callingPackageName, int targetUserId,
        in IGetAppFunctionActivityStatesCallback callback);

    // Enabled-state lifecycle
    void isAppFunctionEnabled(
        in String callingPackage, in String targetPackage,
        in String functionIdentifier, in UserHandle userHandle,
        in IIsAppFunctionEnabledCallback callback);
    void setAppFunctionEnabled(
        in String callingPackage, in String functionIdentifier,
        in UserHandle userHandle, int enabledState,
        in ISetAppFunctionEnabledCallback callback);

    // Runtime (dynamic) registration
    void registerAppFunctions(in String packageName, in List<String> functionIds,
        in IAppFunctionExecutor executor, in IBinder activityToken);
    void unregisterAppFunctions(in String packageName, in List<String> functionIds,
        in IAppFunctionExecutor executor);
}
```

Note the distinct enabled-state callbacks: `IIsAppFunctionEnabledCallback` for
the query path and `ISetAppFunctionEnabledCallback` for the mutation path. The
runtime-registration path passes an `IAppFunctionExecutor` (the in-process
callback the system invokes for dynamically registered functions) rather than
binding a separate component.

**IAppFunctionService** (system\_server-to-target app, `oneway`):

```
// frameworks/base/core/java/android/app/appfunctions/IAppFunctionService.aidl

oneway interface IAppFunctionService {
    void executeAppFunction(
        in ExecuteAppFunctionRequest request,
        in String callingPackage,
        in android.content.pm.SigningInfo callingPackageSigningInfo,
        in ICancellationCallback cancellationCallback,
        in IExecuteAppFunctionCallback callback);
}
```

The `oneway` modifier is critical: the system\_server does not block waiting
for the target app to finish. Results flow back through the
`IExecuteAppFunctionCallback`.

### 51.2.6 The Target: AppFunctionService

Target apps extend `AppFunctionService` and implement a single abstract method:

```java
// frameworks/base/core/java/android/app/appfunctions/AppFunctionService.java

@MainThread
public abstract void onExecuteFunction(
        @NonNull ExecuteAppFunctionRequest request,
        @NonNull String callingPackage,
        @NonNull SigningInfo callingPackageSigningInfo,
        @NonNull CancellationSignal cancellationSignal,
        @NonNull OutcomeReceiver<ExecuteAppFunctionResponse, AppFunctionException> callback);
```

The service enforces that only system\_server (which holds
`BIND_APP_FUNCTION_SERVICE`) can call it:

```java
// frameworks/base/core/java/android/app/appfunctions/AppFunctionService.java

if (context.checkCallingPermission(BIND_APP_FUNCTION_SERVICE)
        == PERMISSION_DENIED) {
    throw new SecurityException("Can only be called by the system server.");
}
```

The manifest declaration requires the binding permission:

```xml
<service android:name=".YourService"
       android:permission="android.permission.BIND_APP_FUNCTION_SERVICE">
    <intent-filter>
      <action android:name="android.app.appfunctions.AppFunctionService" />
    </intent-filter>
</service>
```

### 51.2.7 Request and Response Wire Format

Both `ExecuteAppFunctionRequest` and `ExecuteAppFunctionResponse` use
AppSearch's `GenericDocument` as their parameter wire format. This is not
arbitrary -- it ensures that function parameters can be described by a schema
that AppSearch already knows how to index and query.

**Request:**

```java
// frameworks/base/core/java/android/app/appfunctions/ExecuteAppFunctionRequest.java

public final class ExecuteAppFunctionRequest implements Parcelable {
    @NonNull private final String mTargetPackageName;
    @NonNull private final String mFunctionIdentifier;
    @NonNull private final Bundle mExtras;
    @NonNull private final GenericDocumentWrapper mParameters;
    @Nullable private final AppInteractionAttribution mAttribution;
```

**Response:**

```java
// frameworks/base/core/java/android/app/appfunctions/ExecuteAppFunctionResponse.java

public final class ExecuteAppFunctionResponse implements Parcelable {
    public static final String PROPERTY_RETURN_VALUE = "androidAppfunctionsReturnValue";
    @NonNull private final GenericDocumentWrapper mResultDocumentWrapper;
    @NonNull private final Bundle mExtras;
    @NonNull private final List<AppFunctionUriGrant> mUriGrants;
```

The return value lives at the key `PROPERTY_RETURN_VALUE` inside the result
`GenericDocument`. The `AppFunction SDK` (a separate Jetpack library) provides
typed wrappers that pack/unpack these documents.

### 51.2.8 Attribution and Interaction Logging

Every execution can carry an `AppInteractionAttribution` describing the
interaction that triggered it. In Android 17 this attribution type moved out of
the appfunctions package into `android.app`. This lets the broader App
Interaction API share it. The flag `FLAG_ENABLE_APP_INTERACTION_API` gates it:

```java
// frameworks/base/core/java/android/app/AppInteractionAttribution.java

public static final int INTERACTION_TYPE_OTHER = 0;        // custom string required
public static final int INTERACTION_TYPE_USER_QUERY = 1;
public static final int INTERACTION_TYPE_USER_SCHEDULED = 2;
```

An attribution carries the interaction type and an optional custom-type string
(when the type is `INTERACTION_TYPE_OTHER`). It also carries an optional
interaction `Uri` that links back to the originating context. The privacy UI uses it to explain to
the user *why* a function ran.

Rather than persisting a per-call history database, Android 17 records each
execution to the platform metrics pipeline (statsd). The system server's
`AppFunctionsLoggerWrapper`
(`frameworks/base/services/appfunctions/.../AppFunctionsLoggerWrapper.java`)
runs on a shared background executor. It emits a structured event for every
success or error. It also normalizes the public attribution constants and tags
the function's type:

```java
// frameworks/base/services/appfunctions/.../AppFunctionsLoggerWrapper.java

static final int FUNCTION_TYPE_UNSPECIFIED = 0;
static final int FUNCTION_TYPE_STATIC = 1;          // AppFunctionService-backed
static final int FUNCTION_TYPE_DYNAMIC_GLOBAL = 2;  // registerAppFunction (Service/global)
static final int FUNCTION_TYPE_DYNAMIC_ACTIVITY = 3;// registerAppFunction (Activity-scoped)

void logAppFunctionSuccess(
        ExecuteAppFunctionAidlRequest request,
        ExecuteAppFunctionResponse response,
        int callingUid,
        long executionStartTimeMillis,
        @AppFunctionMetadata.AppFunctionType int appFunctionType) { ... }
```

The logged event captures these values:

- The calling UID and the target.
- The interaction type, derived from the request's `AppInteractionAttribution`.
- The function type (static vs. dynamic, global vs. activity-scoped).
- The response code.
- The execution latency, measured from after the service bind completed.

### 51.2.9 Error Handling

`AppFunctionException` defines a categorized error code scheme:

```java
// frameworks/base/core/java/android/app/appfunctions/AppFunctionException.java

// Request errors (1000-1999)
public static final int ERROR_DENIED = 1000;
public static final int ERROR_INVALID_ARGUMENT = 1001;
public static final int ERROR_DISABLED = 1002;
public static final int ERROR_FUNCTION_NOT_FOUND = 1003;

// System errors (2000-2999)
public static final int ERROR_SYSTEM_ERROR = 2000;
public static final int ERROR_CANCELLED = 2001;
public static final int ERROR_ENTERPRISE_POLICY_DISALLOWED = 2002;

// App errors (3000-3999)
public static final int ERROR_APP_UNKNOWN_ERROR = 3000;
```

The `getErrorCategory()` method maps ranges to categories:

```java
public int getErrorCategory() {
    if (mErrorCode >= 1000 && mErrorCode < 2000) return ERROR_CATEGORY_REQUEST_ERROR;
    if (mErrorCode >= 2000 && mErrorCode < 3000) return ERROR_CATEGORY_SYSTEM;
    if (mErrorCode >= 3000 && mErrorCode < 4000) return ERROR_CATEGORY_APP;
    return ERROR_CATEGORY_UNKNOWN;
}
```

### 51.2.10 System Server Implementation

A thin `SystemService`,
`frameworks/base/services/appfunctions/java/com/android/server/appfunctions/AppFunctionManagerService.java`,
constructs and publishes the binder under `Context.APP_FUNCTION_SERVICE` and
forwards the user lifecycle. The real logic lives in
`AppFunctionManagerServiceImpl`, which extends `IAppFunctionManager.Stub` and
coordinates the collaborators wired up by the `SystemService`:

```java
// frameworks/base/services/appfunctions/.../AppFunctionManagerServiceImpl.java

public class AppFunctionManagerServiceImpl extends IAppFunctionManager.Stub {
    private final RemoteServiceCaller<IAppFunctionService> mRemoteServiceCaller;
    private final CallerValidator mCallerValidator;
    private final AppFunctionsLoggerWrapper mLoggerWrapper;
    private final IUriGrantsManager mUriGrantsManager;
    private final UriGrantsManagerInternal mUriGrantsManagerInternal;
    private final MultiUserDynamicAppFunctionRegistry mDynamicAppFunctionRegistry;
    private final AppFunctionMetadataReader mAppFunctionMetadataReader;
    private final AppFunctionMetadataObserver mAppFunctionMetadataObserver;
    private final VisibilityHelper mVisibilityHelper;
    private final ActivityTaskManagerInternal mActivityTaskManagerInternal;
    @Nullable private final AppInteractionService mAppInteractionService;
    @Nullable private final AppInteractionManagerInternal mAppInteractionManagerInternal;
    ...
```

Key supporting classes:

| Class | Responsibility |
|-------|---------------|
| `RemoteServiceCallerImpl` | Binds to target `AppFunctionService`, manages connection lifecycle |
| `CallerValidatorImpl` | Enforces `EXECUTE_APP_FUNCTIONS` / `EXECUTE_APP_FUNCTIONS_SYSTEM`, `accessLevel`, and allowlist checks |
| `MetadataSyncAdapter` | Syncs runtime function metadata in AppSearch to match the static metadata on package changes |
| `AppFunctionPackageMonitor` | Watches for package install/update/remove |
| `MultiUserDynamicAppFunctionRegistry` | Holds runtime (`registerAppFunction`) registrations per user |
| `AppFunctionMetadataReader` | Reads static (AppSearch) and dynamic metadata for discovery/state |
| `AppFunctionMetadataObserver` | Drives `observeAppFunctions` from AppSearch change observers |
| `SystemAppFunctionAllowlistReader` | Resolves the signed agent allowlist via `AllowlistManager` |
| `AppFunctionsLoggerWrapper` | Emits statsd interaction events for each execution |
| `AppFunctionSafetyEvaluationHelper` | Evaluates pre-request and post-response `SafetyEvent`s with `SafetyEvaluatorManagerService` |
| `AppInteractionManagerService` | Exposes `AppInteractionManagerInternal` and session/access APIs |
| `AppInteractionAccessService` (permission subsystem) | Persists per (interactor, target) access state and flags |

### 51.2.11 Function Discovery via AppSearch

The `AppFunctionStaticMetadata` documents themselves are indexed into
AppSearch by the AppSearch apps-indexer (the schema is owned by
`com.android.server.appsearch.appsindexer`, per
`AppFunctionStaticMetadataHelper`). When a package is installed, updated, or
the device boots, the `MetadataSyncAdapter` *reads* those static documents.
It creates or removes the matching `AppFunctionRuntimeMetadata` documents
(which carry the per-function enabled state) so the two stay in sync. Agents
discover functions by querying AppSearch:

```mermaid
sequenceDiagram
    participant PM as PackageManager
    participant MSync as MetadataSyncAdapter
    participant AS as AppSearch

    PM->>MSync: onPackageChanged(pkg)
    MSync->>AS: Read AppFunctionStaticMetadata (apps-indexer owned)
    MSync->>AS: PutDocumentsRequest(AppFunctionRuntimeMetadata)
    AS-->>MSync: success

    Note over AS: AppFunctionStaticMetadata now queryable by agents with package visibility
```

### 51.2.12 SafeOneTimeExecuteAppFunctionCallback

A critical defensive wrapper ensures exactly-once delivery:

```java
// frameworks/base/core/java/android/app/appfunctions/SafeOneTimeExecuteAppFunctionCallback.java

public class SafeOneTimeExecuteAppFunctionCallback {
    private final AtomicBoolean mOnResultCalled = new AtomicBoolean(false);
    @NonNull private final IExecuteAppFunctionCallback mCallback;
    @Nullable private ArrayList<CompletionCallback> mCompletionCallbacks;
    @Nullable private final BeforeCompletionCallback mBeforeCompletionCallback;
    private final AtomicLong mExecutionStartTimeAfterBindMillis = new AtomicLong();

    public void onResult(@NonNull ExecuteAppFunctionResponse result) {
        if (!mOnResultCalled.compareAndSet(false, true)) {
            Log.w(TAG, "Ignore subsequent calls to onResult/onError()");
            return;
        }
        try {
            if (mBeforeCompletionCallback != null) {
                mBeforeCompletionCallback.beforeOnSuccess(result);
            }
            mCallback.onSuccess(result);
            if (mCompletionCallbacks != null) {
                for (CompletionCallback completionCallback : mCompletionCallbacks) {
                    completionCallback.finalizeOnSuccess(
                            result, mExecutionStartTimeAfterBindMillis.get());
                }
            }
        } catch (RemoteException ex) {
            Log.w(TAG, "Failed to invoke the callback", ex);
        }
    }

    public void onError(@NonNull AppFunctionException error) {
        if (!mOnResultCalled.compareAndSet(false, true)) {
            Log.w(TAG, "Ignore subsequent calls to onResult/onError()");
            return;
        }
        try {
            mCallback.onError(error);
            if (mCompletionCallbacks != null) {
                for (CompletionCallback completionCallback : mCompletionCallbacks) {
                    completionCallback.finalizeOnError(
                            error, mExecutionStartTimeAfterBindMillis.get());
                }
            }
        } catch (RemoteException ex) {
            Log.w(TAG, "Failed to invoke the callback", ex);
        }
    }
```

This design pattern is essential because:

1. **Target apps might call back multiple times** -- The `AppFunctionService`
   is third-party code that might erroneously invoke the callback twice.
   The `AtomicBoolean.compareAndSet()` ensures only the first call succeeds.

2. **RemoteException swallowing** -- If the calling process has died by the
   time the result arrives, the `RemoteException` is logged and
   swallowed. The system server does not crash.

3. **Completion hooks** -- The `BeforeCompletionCallback` and
   `CompletionCallback`s let the system server perform actions (like
   logging, URI grants, and access history recording) around the callback
   delivery. Multiple completion callbacks can be appended onto one wrapper.
   They are invoked in order:

```java
    public interface CompletionCallback {
        void finalizeOnSuccess(
                ExecuteAppFunctionResponse result, long executionStartTimeMillis);
        void finalizeOnError(
                AppFunctionException error, long executionStartTimeMillis);
    }

    public interface BeforeCompletionCallback {
        void beforeOnSuccess(ExecuteAppFunctionResponse result);
    }
```

4. **Latency tracking** -- The `mExecutionStartTimeAfterBindMillis` field
   records when execution began after service binding completed, allowing
   the system to distinguish binding overhead from execution time.

5. **Disable mechanism** -- The `disable()` method can prevent any further
   callback delivery. It is used when the request is canceled or
   timed out.

### 51.2.13 The executeAppFunction Implementation Deep Dive

The system server's `executeAppFunction` method is the most critical path in
the entire framework. Let us trace it line by line from the AIDL entry point
through to the target service binding.

**Step 1: Entry and initial validation.**

```java
// frameworks/base/services/appfunctions/.../AppFunctionManagerServiceImpl.java

@Override
public ICancellationSignal executeAppFunction(
        @NonNull ExecuteAppFunctionAidlRequest requestInternal,
        @NonNull IExecuteAppFunctionCallback executeAppFunctionCallback) {

    int callingUid = Binder.getCallingUid();
    int callingPid = Binder.getCallingPid();

    final SafeOneTimeExecuteAppFunctionCallback safeExecuteAppFunctionCallback =
            initializeSafeExecuteAppFunctionCallback(
                    requestInternal, executeAppFunctionCallback, callingUid);

    String validatedCallingPackage;
    try {
        validatedCallingPackage =
                mCallerValidator.validateCallingPackage(requestInternal.getCallingPackage());
        mCallerValidator.verifyTargetUserHandle(
                requestInternal.getUserHandle(), validatedCallingPackage);
    } catch (SecurityException exception) {
        safeExecuteAppFunctionCallback.onError(
                new AppFunctionException(
                        AppFunctionException.ERROR_DENIED, exception.getMessage()));
        return null;
    }
```

The `SafeOneTimeExecuteAppFunctionCallback` wrapper ensures that exactly one
response (success or error) is delivered, even if the target app sends multiple
replies or crashes before responding.

**Step 2: Asynchronous execution on the thread pool.**

```java
    ICancellationSignal localCancelTransport = CancellationSignal.createTransport();

    THREAD_POOL_EXECUTOR.execute(
            () -> {
                try {
                    executeAppFunctionInternal(
                            requestInternal,
                            callingUid, callingPid,
                            localCancelTransport,
                            safeExecuteAppFunctionCallback,
                            executeAppFunctionCallback.asBinder());
                } catch (Exception e) {
                    safeExecuteAppFunctionCallback.onError(
                            mapExceptionToExecuteAppFunctionResponse(e));
                }
            });
    return localCancelTransport;
}
```

The work is dispatched to `THREAD_POOL_EXECUTOR` (defined in
`AppFunctionExecutors`) to avoid blocking the Binder thread pool.

**Step 3: Permission and state validation.**

```java
@WorkerThread
private void executeAppFunctionInternal(...) {
    // Enterprise policy check
    if (!mCallerValidator.verifyEnterprisePolicyIsAllowed(callingUser, targetUser)) {
        safeExecuteAppFunctionCallback.onError(
                new AppFunctionException(
                        AppFunctionException.ERROR_ENTERPRISE_POLICY_DISALLOWED, ...));
        return;
    }

    // Empty target package check
    if (TextUtils.isEmpty(targetPackageName)) {
        safeExecuteAppFunctionCallback.onError(
                new AppFunctionException(
                        AppFunctionException.ERROR_INVALID_ARGUMENT, ...));
        return;
    }
```

**Step 4: Future-chained permission, interaction access, enabled-state, and safety checks.**

The implementation uses `AndroidFuture.thenCompose()` for non-blocking
permission and `accessLevel` verification. It then checks `checkAppInteractionAccess(...)`,
looks up enabled state in AppSearch, and optionally evaluates request safety:

```java
// frameworks/base/services/appfunctions/.../AppFunctionManagerServiceImpl.java (lines 502-585)
    mCallerValidator
            .verifyCallerCanExecuteAppFunction(...)
            .thenApply(canExecuteResult -> {
                validateExecuteAppFunctionRequestTargetScope(...);
                return canExecuteResult;
            })
            .thenCompose(canExecuteResult -> {
                boolean allowed = checkAppInteractionAccess(
                        callingUid, callingPid, requestInternal.getSession(),
                        requestInternal.getCallingPackage(), targetPackageName,
                        targetUser.getIdentifier());
                if (!allowed) {
                    throw new SecurityException("User denied app interaction...");
                }
                return AndroidFuture.completedFuture(canExecuteResult);
            })
            .thenCompose(canExecuteResult ->
                    isAppFunctionEnabledInternal(...)
                            .thenApply(isEnabled -> {
                                if (!isEnabled) {
                                    throw new DisabledAppFunctionException(
                                            "The app function is disabled");
                                }
                                return canExecuteResult;
                            }))
            .thenCompose(canExecuteResult -> {
                if (isSafetyEvaluatorEnabled() && requestInternal.getSession() != null) {
                    return AppFunctionSafetyEvaluationHelper
                            .evaluateExecuteAppFunctionRequest(
                                    requestInternal, localCancelTransport)
                            .thenApply(v -> canExecuteResult);
                }
                return CompletableFuture.completedFuture(canExecuteResult);
            })
```

**Step 5: Dynamic dispatch or multi-service resolution and binding.**

Static targets route through `executeMultiServiceAppFunctionInternal(...)`
(`AppFunctionManagerServiceImpl.java:603,721`), while dynamic targets invoke
`mDynamicAppFunctionRegistry.executeAppFunction(...)`. When the caller has
`EXECUTE_APP_FUNCTIONS`, the system uses `BIND_FOREGROUND_SERVICE` to elevate
the target service's process priority. Self-calls (same package) do not get
this elevation. Before returning responses, `SafeOneTimeExecuteAppFunctionCallback`
runs an optional `ResponseInterceptor` backed by
`AppFunctionSafetyEvaluationHelper.evaluateExecuteAppFunctionResponse(...)`
(`AppFunctionManagerServiceImpl.java:1684-1689`).

### 51.2.14 The RemoteServiceCaller Pattern

`RemoteServiceCallerImpl` implements the one-shot service binding pattern:

```java
// frameworks/base/services/appfunctions/.../RemoteServiceCallerImpl.java

public class RemoteServiceCallerImpl<T> implements RemoteServiceCaller<T> {
    public boolean runServiceCall(
            Intent intent, int bindFlags, UserHandle userHandle,
            long cancellationTimeoutMillis, CancellationSignal cancellationSignal,
            RunServiceCallCallback<T> callback, IBinder callerBinder) {

        OneOffServiceConnection serviceConnection =
                new OneOffServiceConnection(intent, bindFlags, userHandle,
                        cancellationTimeoutMillis, cancellationSignal,
                        callback, callerBinder);
        return serviceConnection.bindAndRun();
    }
```

The `OneOffServiceConnection` is a `ServiceConnection` that:

1. Calls `Context.bindServiceAsUser()` to connect to the target
2. Sets a cancellation listener that triggers unbinding after a timeout
3. Links to the caller's binder death to cancel if the caller dies
4. Unbinds automatically after the callback completes

```java
private class OneOffServiceConnection
        implements ServiceConnection, ServiceUsageCompleteListener {

    public boolean bindAndRun() {
        boolean bindServiceResult =
                mContext.bindServiceAsUser(mIntent, this, mFlags, mUserHandle);

        if (bindServiceResult) {
            mCancellationSignal.setOnCancelListener(() -> {
                mCallback.onCancelled();
                mHandler.postDelayed(mCancellationTimeoutRunnable,
                        mCancellationTimeoutMillis);
            });
            mDirectServiceVulture = () -> {
                Slog.w(TAG, "Caller process onDeath signal received");
                mCancellationSignal.cancel();
            };
            mCallerBinder.linkToDeath(mDirectServiceVulture, 0);
        }
        return bindServiceResult;
    }
```

This pattern ensures that the service connection is always cleaned up,
even if the caller crashes, the target crashes, or the user cancels.

### 51.2.15 Multi-User Support

The service implementation is multi-user aware. Each user has:

- Their own AppSearch database for static function metadata
- Their own `PackageMonitor` for tracking package changes
- Their own slice of the `MultiUserDynamicAppFunctionRegistry` for runtime
  registrations
- Separate access state and flags per (agent, target) pair, persisted by the
  permission subsystem

```java
// AppFunctionManagerServiceImpl.java

public void onUserUnlocked(TargetUser user) {
    if (enableDynamicAppFunctions()) {
        mAppFunctionMetadataObserver.registerAppSearchObserverForUser(user);
    } else {
        registerAppSearchObserver(user);
    }
    trySyncRuntimeMetadata(user.getUserHandle(), ...);
    PackageMonitor pkgMonitorForUser =
            AppFunctionPackageMonitor.registerPackageMonitorForUser(
                    mContext, user, mAppFunctionMetadataObserver);
    mPackageMonitors.append(user.getUserIdentifier(), pkgMonitorForUser);
    mDynamicAppFunctionRegistry.onUserUnlocked(user, ...);
}

public void onUserStopping(@NonNull TargetUser user) {
    if (enableDynamicAppFunctions()) {
        mAppFunctionMetadataObserver.unregisterAppSearchObserverForUser(user);
    } else {
        MetadataSyncPerUser.removeUserSyncAdapter(user.getUserHandle());
    }
    mPackageMonitors.get(user.getUserIdentifier()).unregister();
    mPackageMonitors.delete(user.getUserIdentifier());
}

public void onUserStopped(@NonNull TargetUser user) {
    mDynamicAppFunctionRegistry.onUserStopped(user);
}
```

When the dynamic-functions flag is on, `AppFunctionMetadataObserver` owns the
per-user AppSearch observer. The observer fans changes out both to internal
metadata caches and to client `observeAppFunctions` callbacks. The runtime
registry is keyed by user so that registrations made by one user's processes are
torn down when that user stops.

### 51.2.16 Agent Allowlist Architecture

In Android 17 the agent allowlist is no longer a merge of `DeviceConfig` and
`Settings.Secure` strings. It is served by the platform `AllowlistManager`
(allowlist id `ALLOWLIST_ID_APP_FUNCTION`), which returns, for a *signed* agent
package, the set of target packages it may access. The AppFunctions service
consumes it through `SystemAppFunctionAllowlistReader`:

```mermaid
graph TD
    A["AllowlistManager<br/>(ALLOWLIST_ID_APP_FUNCTION)"] --> B["SystemAppFunctionAllowlistReader<br/>(ArrayMap cache + change listener)"]
    B --> C["CallerValidatorImpl.<br/>isAllowlistedExecuteAppFunctionHolder(...)"]
    C --> E{"Agent allowed<br/>for target?"}
    E -->|"Self-call or wildcard or listed target"| F["Allowed (HAS_PERMISSION / SAME_PACKAGE)"]
    E -->|Not listed| G[CAN_EXECUTE_APP_FUNCTIONS_DENIED_NOT_ALLOWLISTED]
```

The reader hashes the agent's latest signing certificate into a `SignedPackage`
and asks `AllowlistManager` for that agent's valid targets. The reader caches
the result in an `ArrayMap`, so repeated executions by the same agent skip the
IPC:

```java
// frameworks/base/services/appfunctions/.../allowlist/SystemAppFunctionAllowlistReader.java

@Override
public CompletableFuture<Boolean> isAllowlisted(
        String agentPackageName, String targetPackageName, int userId) {
    if (agentPackageName.equals(targetPackageName)) {
        return AndroidFuture.completedFuture(true);   // own functions always allowed
    }
    SignedPackage agentSignedPackage =
            new SignedPackage(agentPackageName, /* certificate digest */ ...);
    maybeStartAlowlistListener();  // [sic] -- spelled this way in the source
    return getValidTargetPackages(agentSignedPackage)
            .thenApply(allowlistTargets ->
                    allowlistTargets.contains(WILDCARD_PACKAGE_NAME)
                            || allowlistTargets.contains(targetPackageName));
}
```

Three behaviors are worth noting:

- **Self-access** (`agent == target`) is implicitly allowed, so an app can
  always invoke its own functions.
- **Wildcard targets**: an agent allowlisted with the wildcard package may
  access any target.
- **Change listening**: on first use the reader registers an
  `OnAllowlistChangedListener` (request id `ALLOWLIST_ID_APP_FUNCTION`).
  Cache entries are invalidated when the platform allowlist updates. They are
  not reloaded from a config string at boot.

### 51.2.17 URI Grants for AppFunction Responses

When a target app returns content URIs in its response, the framework can
grant temporary URI permissions to the calling agent:

```java
// AppFunctionManagerServiceImpl.java

private final IUriGrantsManager mUriGrantsManager;
private final UriGrantsManagerInternal mUriGrantsManagerInternal;
private final IBinder mPermissionOwner;

// In constructor:
mPermissionOwner = mUriGrantsManagerInternal.newUriPermissionOwner("appfunctions");
```

The `AppFunctionUriGrant` objects in the response specify which URIs should be
granted to the agent. The grant is issued through
`mUriGrantsManager.grantUriPermissionFromOwner(mPermissionOwner, ...)`. This ties
it to the AppFunctions permission owner, so the system can revoke it later. The
grants live until the owner releases them or the device reboots.

### 51.2.18 Shell Command Support

The service implements `onShellCommand()` for developer debugging:

```java
// AppFunctionManagerServiceImpl.java

@Override
public void onShellCommand(
        FileDescriptor in, FileDescriptor out, FileDescriptor err,
        @NonNull String[] args, ShellCallback callback,
        @NonNull ResultReceiver resultReceiver) {
    new AppFunctionManagerServiceShellCommand(mContext, this)
            .exec(this, in, out, err, args, callback, resultReceiver);
}
```

Available via `adb shell cmd app_function`.

### 51.2.19 Service Startup and Lifecycle

The framework is a `SystemService`. `AppFunctionManagerService.onStart()`
publishes the binder under `Context.APP_FUNCTION_SERVICE` (only when
`AppFunctionManagerConfiguration.isSupported(context)` is true). It also
publishes the `AppInteractionService` local service, but only when the App
Interaction API flag is on:

```java
// frameworks/base/services/appfunctions/.../AppFunctionManagerService.java

@Override
public void onStart() {
    if (AppFunctionManagerConfiguration.isSupported(getContext())) {
        publishBinderService(Context.APP_FUNCTION_SERVICE, mServiceImpl);
        if (android.permission.flags.Flags.appInteractionAccessControlEnabled()) {
            publishLocalService(AppFunctionManagerInternal.class, mLocalService);
        }
    }
    if (Flags.enableAppInteractionApi()) {
        publishLocalService(
                AppInteractionService.class, Objects.requireNonNull(mAppInteractionService));
    }
}
```

Per-user state is set up and torn down through `onUserStarting`,
`onUserUnlocked`, `onUserStopping`, and `onUserStopped` (51.2.15). The agent
allowlist is no longer primed at a boot phase. It is fetched lazily from
`AllowlistManager` on first use. A change listener keeps it fresh (51.2.16).

---

## 51.3 Computer Control

Computer Control is the framework that lets AI agents programmatically interact
with applications through a virtual display. It debuted (flag-gated) in Android
16 and was substantially expanded and reworked in Android 17. An agent does not
need apps to implement specific APIs. The agent can launch any app on a headless
virtual display, observe the screen with screenshots, inject tap/swipe events,
and read accessibility trees. This is the same paradigm that "computer use" AI
agents use.

Computer Control is built on top of `VirtualDeviceManager`. For that reason,
its virtual-display, input, and lifecycle machinery is covered in depth in Chapter
52 (CompanionDeviceManager and Virtual Devices). This section focuses on the
agent-facing session API and how it complements AppFunctions.

**Source tree (Android 17):**

```
frameworks/base/core/java/android/companion/virtual/computercontrol/
    ComputerControlSession.java                  -- Core session API
    ComputerControlSessionParams.java            -- Session configuration
    ComputerControlNotificationParams.java       -- Cross-device notification parameters
    ComputerControlUiSnapshot.java               -- Structured UI snapshot
    InteractiveMirror.java                       -- Mirror display for user view
    ComputerControlConsentManager.java           -- Per-session consent flow
    LifecycleState.java / LifecycleStateTracker.java -- Session lifecycle states
    AutomatedPackageListener.java                -- Package change notifications
    IComputerControlSession.aidl                 -- Session Binder interface
    IComputerControlSessionCallback.aidl         -- Creation lifecycle callback
    IComputerControlLifecycleCallback.aidl       -- Lifecycle-state callback
    IComputerControlConsentManager.aidl          -- Consent Binder interface
    IInteractiveMirror.aidl                      -- Mirror display interface
    IAutomatedPackageListener.aidl               -- Package listener interface
    IStabilityListener.aidl                      -- Server-to-agent stability callbacks

frameworks/base/libs/computercontrol/              -- Extension library (sidecar APIs)
    src/com/android/extensions/computercontrol/
        ComputerControlExtensions.java           -- Entry point
        ComputerControlSession.java              -- Extension session wrapper
        AutomatedPackageListener.java            -- Extension listener
        view/MirrorView.java                     -- Mirror display view
```

### 51.3.1 Architecture

```mermaid
graph TB
    subgraph "Agent App Process"
        CCE[ComputerControlExtensions]
        CCS_EXT["ComputerControlSession<br/>Extension"]
    end

    subgraph "system_server"
        VDM[VirtualDeviceManager]
        CCS_SVC["ComputerControlSession<br/>Service-side"]
        AP["ComputerControlAccessibilityProxy<br/>(system-owned)"]
        VD[Virtual Display]
        VTS[Virtual Touchscreen]
    end

    subgraph "Target App"
        ACTIVITY["Activity on<br/>Virtual Display"]
    end

    CCE -- "requestSession()" --> VDM
    VDM -- "creates" --> VD
    VDM -- "creates" --> VTS
    VDM -- "callback" --> CCS_EXT
    CCS_EXT -- "tap/swipe/text (async)" --> CCS_SVC
    CCS_SVC -- "inject touch" --> VTS
    VD -- "render" --> ACTIVITY
    CCS_EXT -- "requestScreenshot()" --> CCS_SVC
    AP -- "accessibility + stability" --> ACTIVITY
```

### 51.3.2 Session Lifecycle

The entry point is `ComputerControlExtensions.getInstance()`, which checks for
`FEATURE_ACTIVITIES_ON_SECONDARY_DISPLAYS` and `VirtualDeviceManager`
availability:

```java
// frameworks/base/libs/computercontrol/.../ComputerControlExtensions.java

private static boolean isAvailable(Context context) {
    if (!context.getPackageManager().hasSystemFeature(
                PackageManager.FEATURE_ACTIVITIES_ON_SECONDARY_DISPLAYS)) {
        return false;
    }
    return context.getSystemService(VirtualDeviceManager.class) != null;
}
```

Session creation flows through `requestSession()`, which requires both
`ACCESS_COMPUTER_CONTROL` and `POST_NOTIFICATIONS` (the latter because a
session posts a user-visible notification):

```java
// frameworks/base/libs/computercontrol/.../ComputerControlExtensions.java

@RequiresPermission(allOf = {Manifest.permission.ACCESS_COMPUTER_CONTROL,
        Manifest.permission.POST_NOTIFICATIONS})
public void requestSession(@NonNull ComputerControlSession.Params params,
        @NonNull @CallbackExecutor Executor executor,
        @NonNull ComputerControlSession.Callback callback) {
    // ... null checks, CompanionDeviceId and NotificationParams conversion ...
    ComputerControlSessionParams sessionParams =
            new ComputerControlSessionParams.Builder()
                    .setName(params.getName())
                    .setTargetComputerControlVersion(mTargetComputerControlVersion)
                    .setTargetPackageNames(params.getTargetPackageNames())
                    .setPreviewIntent(params.getPreviewIntent())
                    .setAppInteractionAttribution(params.getAppInteractionAttribution())
                    .setCompanionDeviceId(companionDeviceId)
                    .setNotificationParams(systemNotificationParams)
                    .build();
    // ... wrap the callback and forward to VirtualDeviceManager ...
}
```

Note that there are no display-geometry setters: the caller does not choose
the virtual display's size, density, or surface (see 51.3.4).

The callback lifecycle mirrors VirtualDeviceManager session creation:

```mermaid
stateDiagram-v2
    [*] --> Pending: requestSession
    Pending --> UserApproval: onSessionPending intentSender
    UserApproval --> Created: User approves
    UserApproval --> Failed: User denies
    Created --> Active: onSessionCreated session
    Active --> Closed: close or framework event
    Failed --> [*]: onSessionCreationFailed errorCode
    Closed --> [*]: onSessionClosed
```

Error codes for session creation:

```java
// frameworks/base/core/java/android/companion/virtual/computercontrol/ComputerControlSession.java

public static final int ERROR_SESSION_LIMIT_REACHED = 1;
public static final int ERROR_DEVICE_LOCKED = 2;
public static final int ERROR_PERMISSION_DENIED = 3;
```

### 51.3.3 The Core Session API

Once created, `ComputerControlSession` exposes a high-level input API:

```java
// frameworks/base/core/java/android/companion/virtual/computercontrol/ComputerControlSession.java

// Launch an app or shortcut
public void launchApplication(@NonNull String packageName);
public void launchApplication(@NonNull ComponentName component);
public void startShortcut(@NonNull String packageName, @NonNull String shortcutId,
        @Nullable Bundle options, @Nullable CancellationSignal cancellationSignal,
        @Nullable Executor executor, @Nullable OutcomeReceiver<Void, InteractionException> receiver);

// Hand over to user
public void handOverApplications(
        @Nullable CancellationSignal cancellationSignal,
        @Nullable Executor executor,
        @Nullable OutcomeReceiver<Void, InteractionException> receiver);

// Asynchronous screenshot and UI snapshot (sync getScreenshot() is deprecated in 17 QPR2)
public void requestScreenshot(@NonNull Executor executor,
        @NonNull OutcomeReceiver<Image, ScreenshotException> receiver,
        @Nullable CancellationSignal cancellationSignal);
public void requestUiSnapshot(@NonNull Executor executor,
        @NonNull OutcomeReceiver<ComputerControlUiSnapshot, ScreenshotException> receiver,
        @Nullable CancellationSignal cancellationSignal);

// Asynchronous gesture-level input (no public low-level send*Event in Android 17)
public void tap(int x, int y, @Nullable CancellationSignal cancellationSignal,
        @Nullable Executor executor, @Nullable OutcomeReceiver<Void, InteractionException> receiver);
public void swipe(int fromX, int fromY, int toX, int toY,
        @Nullable CancellationSignal cancellationSignal,
        @Nullable Executor executor, @Nullable OutcomeReceiver<Void, InteractionException> receiver);
public void longPress(int x, int y, @Nullable CancellationSignal cancellationSignal,
        @Nullable Executor executor, @Nullable OutcomeReceiver<Void, InteractionException> receiver);
public void insertText(@NonNull String text, boolean replaceExisting, boolean commit,
        @Nullable CancellationSignal cancellationSignal,
        @Nullable Executor executor, @Nullable OutcomeReceiver<Void, InteractionException> receiver);
public void performAction(@Action int actionCode, @Nullable CancellationSignal cancellationSignal,
        @Nullable Executor executor, @Nullable OutcomeReceiver<Void, InteractionException> receiver);

// Mirror display
@Nullable public InteractiveMirror createInteractiveMirror(
        IResultReceiver a11yEmbeddedConnectionReceiver);

// UI stability
public void setStabilityListener(
        @NonNull Duration duration, @NonNull Executor executor,
        @NonNull StabilityListener listener);
public void clearStabilityListener();
```

Note that in Android 17 the platform session no longer exposes public
low-level `sendKeyEvent` / `sendTouchEvent` methods. Agents drive the UI through
the gesture API (`tap`, `swipe`, `longPress`, `performAction`) and `insertText`.
In Android 17 QPR2, all input methods and `handOverApplications()` on the
platform `ComputerControlSession` use asynchronous `OutcomeReceiver` and
`CancellationSignal` callbacks. The synchronous `getScreenshot()` method is
deprecated in favor of `requestScreenshot()` (`ComputerControlSession.java:589,750`).
The extension library keeps synchronous overloads alongside the async ones for
backward compatibility.

Screenshots are captured through an `ImageReader` whose `Surface` passes
to the system server via `IComputerControlSession.initialize()`; the server
renders the virtual display into it. The deprecated `getScreenshot()` method
(`ComputerControlSession.java:592-595`) delegates to `requestScreenshotSync()`,
while `requestScreenshot()` and `onImageAvailable()` guard `mImageReader`
under `mImageReaderLock`:

```java
// frameworks/base/core/java/android/companion/virtual/computercontrol/ComputerControlSession.java

// Constructor (lines 451-455)
mImageReader = ImageReader.newInstance(width, height,
        PixelFormat.RGBA_8888, /* maxImages= */ 2);
mImageReader.setOnImageAvailableListener(reader -> onImageAvailable(), mHandler);
mSession.initialize(mRemoteLifecycleCallback, mImageReader.getSurface());

// Synchronous adapter (lines 592-595); requestScreenshot() guards mImageReader with mImageReaderLock
@Nullable
public Image getScreenshot() {
    return requestScreenshotSync();
}
```

### 51.3.4 Session Parameters

`ComputerControlSessionParams` names the session and scopes what it may
automate; it does not configure the virtual display:

```java
// frameworks/base/core/java/android/companion/virtual/computercontrol/ComputerControlSessionParams.java

public final class ComputerControlSessionParams implements Parcelable {
    private final String mName;
    private final int mTargetComputerControlVersion;
    private final List<String> mTargetPackageNames;
    private final PendingIntent mPreviewIntent;
    private final AppInteractionAttribution mAppInteractionAttribution;
    private final CompanionDeviceId mCompanionDeviceId;
    @Nullable
    private final NotificationParams mNotificationParams;
```

The session display's size and density are chosen server-side:
`ComputerControlSessionImpl.createSessionDisplayConfig()` derives them from
the user's main (reference) display rather than from anything the caller
passes.

The `targetPackageNames` field restricts which apps can be launched in the
session. Each package must have a valid launcher intent and cannot be the
device permission controller.

### 51.3.5 Interactive Mirror

The `InteractiveMirror` (created via `ComputerControlSession.createInteractiveMirror`)
mirrors the session's virtual display onto a caller-supplied `Surface` and
allows a human user to observe and interact simultaneously:

```java
// frameworks/base/core/java/android/companion/virtual/computercontrol/InteractiveMirror.java

public final class InteractiveMirror implements AutoCloseable {
    public void setInteractive(boolean interactive);
    public void resize(int width, int height);
    public void updateInsets(@Nullable Insets insets);
    public void close();
}
```

This enables a "co-pilot" pattern where an AI agent drives the automation
while a human watches and, when `setInteractive(true)`, can intervene.

### 51.3.6 UI Stability Detection

Knowing when an app's UI has "settled" is critical for AI agents that need
to screenshot and analyze before acting. The `StabilityListener` interface
provides this signal:

```java
// frameworks/base/core/java/android/companion/virtual/computercontrol/ComputerControlSession.java

public interface StabilityListener {
    void onSessionStable();
    default void onSessionUnstable(@UnstableReason int reason) {}
}
```

The platform `ComputerControlAccessibilityProxy` (51.3.27) watches accessibility
events and a first-frame signal. It uses them to decide when the display content
has settled. Then it invokes the registered `StabilityListener`.

### 51.3.7 Accessibility Integration

In Android 17 QPR2, the system server owns `ComputerControlAccessibilityProxy`,
which extends `AccessibilityDisplayProxy` and is registered for the session's
virtual display (`services/companion/.../computercontrol/ComputerControlAccessibilityProxy.java`):

```java
// frameworks/base/services/companion/java/com/android/server/companion/virtual/
//   computercontrol/ComputerControlAccessibilityProxy.java

final class ComputerControlAccessibilityProxy extends AccessibilityDisplayProxy
        implements AutoCloseable {
    // system-owned proxy registered for the session's virtual display
}
```

This gives the agent structured information about the UI (view hierarchy,
content descriptions, bounding boxes) asynchronously via `requestUiSnapshot()`
(`ComputerControlSession.java:841-879`). Server-side, `ComputerControlSessionImpl.requestUiSnapshot()`
(`ComputerControlSessionImpl.java:1930-1947`) reads `mA11yProxy.getWindows()` and builds a
`ComputerControlUiSnapshot`. By contrast, `getAccessibilityWindows()` is `@Deprecated`
(`ComputerControlSession.java:1218-1223`; extension
`libs/computercontrol/.../ComputerControlSession.java:877-879`) and unconditionally returns
`Collections.emptyList()`. So the agent does not rely only on pixel-level screenshot
analysis. The proxy also drives `StabilitySignalTracker` (51.3.27).

### 51.3.8 Automated Package Listener

Launcher apps can register to be notified when apps are being automated:

```java
// frameworks/base/libs/computercontrol/.../ComputerControlExtensions.java

public void registerAutomatedPackageListener(
        @NonNull Context context,
        @NonNull @CallbackExecutor Executor executor,
        @NonNull AutomatedPackageListener listener) {
    VirtualDeviceManager vdm = context.getSystemService(VirtualDeviceManager.class);
    vdm.registerAutomatedPackageListener(executor, platformListener);
}
```

This allows the launcher to display an indicator that an app is currently
under AI control.

### 51.3.9 Integration with VirtualDeviceManager

Computer Control builds on top of the VirtualDeviceManager framework
(Chapter 52). The relationship is:

```mermaid
graph LR
    CCE[ComputerControlExtensions] --> VDM[VirtualDeviceManager]
    VDM --> VDD[VirtualDeviceParams]
    VDM --> VDisplay[Virtual Display]
    VDM --> VInput[Virtual Input Devices]
    CCS[ComputerControlSession] --> VDisplay
    CCS --> VInput
```

The key difference from general VirtualDevice usage is that Computer Control
sessions create a **trusted** virtual display with input injection
capabilities. The system server enforces that only the session owner can
inject input events.

### 51.3.10 Extension-Layer Action API

In Android 17 the extension library exposes a high-level, gesture-oriented API
rather than low-level event wrappers. The earlier `TouchEvent` / `KeyEvent`
wrapper classes and a `sendTouchEvent` path are gone. An agent works in screen
coordinates, and the extension translates them to platform input:

```java
// frameworks/base/libs/computercontrol/.../ComputerControlSession.java

public void tap(int x, int y);
public void swipe(int fromX, int fromY, int toX, int toY, ...);
public void longPress(int x, int y);
public void performAction(@Action int actionCode);  // only ACTION_GO_BACK is defined
```

Each call forwards to the platform `ComputerControlSession`. That session routes
touch gestures to `VirtualTouchscreen` and injects `ACTION_GO_BACK` via
`InputManagerGlobal`. It also resets the stability state, so the agent's
`StabilityListener` can detect when the UI has re-settled (51.3.27).

### 51.3.11 Text Insertion API

For text fields, the extension session provides a high-level `insertText()`
that avoids the complexity of individual key events:

```java
// frameworks/base/libs/computercontrol/.../ComputerControlSession.java

public void insertText(@NonNull String text, boolean replaceExisting, boolean commit);
```

On the server side this prefers the `InputConnection` path (51.3.29) to
manipulate the focused text field directly. The `commit` parameter triggers an
IME action (like pressing "Done" or "Send"); `replaceExisting` clears the
field's current contents before inserting.

### 51.3.12 Screenshots and the Perceive-Act Loop

Beyond input, the extension session exposes `requestScreenshot()` (and the
deprecated synchronous `getScreenshot()`), delivering an `Image` captured from
the trusted virtual display:

```java
// frameworks/base/libs/computercontrol/.../ComputerControlSession.java

public void requestScreenshot(@NonNull @CallbackExecutor Executor executor,
        @NonNull OutcomeReceiver<Image, ScreenshotException> receiver,
        @Nullable CancellationSignal cancellationSignal);
```

Together with `requestUiSnapshot()` / the accessibility tree (51.3.7) and the
stability signal (51.3.27), this completes the perceive-act loop. An agent
requests a screenshot and reasons about the pixels or accessibility nodes.
Then it acts with `tap`/`swipe`/`insertText`, waits for `onSessionStable()`, and
captures the next frame.

### 51.3.13 Interactive Mirror and Co-Pilot Pattern

In Android 17 the extension-layer `ComputerControlSession` returns the platform
`InteractiveMirror` directly. It does not wrap it in a separate type. The
extension library also ships a `MirrorView` (a `FrameLayout`) that hosts the
mirror inside an agent's own UI:

```java
// frameworks/base/libs/computercontrol/.../ComputerControlSession.java

public InteractiveMirror createInteractiveMirror(
        IResultReceiver a11yEmbeddedConnectionReceiver) {
    return mSession.createInteractiveMirror(a11yEmbeddedConnectionReceiver);
}
```

The `MirrorView` (`frameworks/base/libs/computercontrol/.../view/MirrorView.java`)
may only be attached to secure, trusted displays.

This enables several important use cases:

1. **Debugging**: Developers can watch AI automation in real-time
2. **Human-in-the-loop**: A user can observe the AI's actions and intervene
3. **Streaming**: The mirror can be used to broadcast automation sessions
4. **Multi-agent**: One agent controls, another observes via the mirror

### 51.3.14 Session Close and Resource Cleanup

```java
// frameworks/base/libs/computercontrol/.../ComputerControlSession.java

@Override
public void close() {
    mSession.close();
}
```

Close is a one-liner that delegates to the platform session. The cleanup
(including the unregistering of the accessibility proxy) happens in the
session's `onClosed` lifecycle callback and not inside `close()` itself. So the
same teardown runs whether the agent closed the session or the framework
did.

### 51.3.15 Stability Detection Architecture

In Android 17 stability detection lives in the platform
`ComputerControlAccessibilityProxy`, driven by a `StabilitySignalTracker`. The
flow is:

```mermaid
graph TB
    A[Tap injected] --> B["resetStabilityState(reason)"]
    C[Key event injected] --> B
    D[App launch] --> B
    E[Caller interaction] --> B
    B --> T["StabilitySignalTracker (timeout = caller Duration)"]

    F[Accessibility events] --> T
    G[First-frame signal] --> T

    T --> J{Quiet for the timeout?}
    J -->|Yes| K["onSessionStable"]
    J -->|No| L["onSessionUnstable(reason)"]
```

The agent registers a `StabilityListener` with a chosen timeout `Duration`. The
tracker fires `onSessionStable()` once accessibility events and first-frame
signals stay quiet for that long. It reports `onSessionUnstable(reason)` while
the screen is still churning (51.3.27).

### 51.3.16 Extension Library File Inventory (Android 17)

The extension library was slimmed down in Android 17. The low-level input
wrappers and the separate idle/stability trackers were removed. The platform
stability proxy and a gesture-level API replace them:

| File | Purpose |
|------|---------|
| `ComputerControlExtensions.java` | Entry point, session factory, automated-package listener registration |
| `ComputerControlSession.java` | Extension session wrapper (gesture API, screenshots, accessibility, stability) |
| `AutomatedPackageListener.java` | Package automation notifications |
| `view/MirrorView.java` | Mirror display view widget (secure/trusted displays only) |

### 51.3.17 Permission Model

Computer Control uses a layered permission model:

```mermaid
graph TD
    A["ACCESS_COMPUTER_CONTROL<br/>(required to create session)"] --> B[Session Creation]
    B --> C["User Approval<br/>(via IntentSender)"]
    C --> D["Session Active"]
    D --> E["Target Package Restriction<br/>(only named packages)"]
    E --> F["Trusted Display<br/>(input injection allowed)"]
```

1. The app must hold `ACCESS_COMPUTER_CONTROL`
2. The system presents a user approval dialog via `IntentSender`
3. Only packages listed in `targetPackageNames` can be launched
4. The virtual display is trusted, enabling input injection
5. The permission controller package is always excluded from automation

### 51.3.18 System-Server Implementation Overview

The extension library described in subsections 51.3.1–51.3.16 is the
**agent-side** API: the client an agent app links and calls. The
**system-server side** of Computer Control lives in a sibling package inside
the VirtualDeviceManager (VDM) service tree. It contains the actual session
state, the policy gates, and the binder objects the extension stubs talk to. It
also contains the integration with the input, display, and accessibility
stacks.

**Source tree:**

```
frameworks/base/services/companion/java/com/android/server/companion/virtual/computercontrol/
    ComputerControlSessionProcessor.java                -- Session creation and policy gate
    ComputerControlSessionImpl.java                     -- Core session binder & AsyncInteraction
    ComputerControlAccessibilityProxy.java              -- System-owned accessibility & stability proxy
    ComputerControlConsentController.java               -- Per-agent/target consent state
    ComputerControlInteractionPolicy.java               -- Local & remote interaction policy checks
    ComputerControlPeripheralNotificationController.java -- Cross-device peripheral notifications
    ComputerControlCrossDeviceHostController.java       -- Cross-device host session payloads
    InteractiveMirrorImpl.java                          -- Mirror display + virtual touchscreen
    AutomatedPackagesRepository.java                    -- Tracks automated packages for launchers
    SessionLifecycle.java                               -- Session lifecycle state machine
    ComputerControlStatsController.java                 -- Metrics
    allowlist/ComputerControlAllowlistController.java   -- AllowlistManager / DeviceConfig allowlists
```

In Android 17 QPR2, `ComputerControlAccessibilityProxy` and
`StabilitySignalTracker` run inside `system_server` rather than the agent
process. The proxy tracks accessibility events and forwards stability callbacks
to the session's `StabilityListener` over `IStabilityListener.aidl` (51.3.6).
The diagram below shows how the extension-side session relates to its
system-server counterparts.

```mermaid
graph LR
    subgraph Agent["Agent app process"]
        EXT["ComputerControlSession (extension)"]
    end
    subgraph SS["system_server: VirtualDeviceManagerService"]
        SP["ComputerControlSessionProcessor"]
        IMPL["ComputerControlSessionImpl"]
        ALLOW["ComputerControlAllowlistController"]
        MIRROR["InteractiveMirrorImpl"]
        APR["AutomatedPackagesRepository"]
    end
    subgraph VDM["VirtualDeviceManager primitives"]
        VD["VirtualDevice + trusted display<br/>+ virtual inputs"]
    end
    EXT -- "requestSession" --> SP
    SP -- "creates" --> IMPL
    IMPL -- "owns" --> VD
    IMPL -- "enforces" --> ALLOW
    IMPL -- "owns" --> MIRROR
    IMPL -- "registers" --> APR
```

The package sits inside `services/companion/`, not inside `services/core/`,
because Computer Control is part of the VDM subsystem. Chapter 52 walks the
general VDM machinery — VirtualDevice creation, virtual display surfaces,
virtual input dispatch — that Computer Control composes on top of.

### 51.3.19 ComputerControlSessionProcessor: Session Creation and Limits

`ComputerControlSessionProcessor` owns the entry-point logic for creating
sessions. The policy flow runs in this order, where `ComputerControlConsentController`
decides only whether the consent *dialog* is needed:

1. **Per-target-app consent check.** `processNewSessionRequestInternal()` queries
   `mConsentController.getUserConsent(...)` for each requested target package
   (`frameworks/base/services/companion/java/com/android/server/companion/virtual/computercontrol/ComputerControlSessionProcessor.java:496-516`).
   When `appInteractionAccessControlEnabled() && computerControlConsentMigration()`
   (`frameworks/base/core/java/android/permission/flags.aconfig:47` and
   `frameworks/base/core/java/android/companion/virtual/flags/flags.aconfig:372`)
   and `mAppInteractionAccessService` is present
   (`ComputerControlConsentController.java:126-144`),
   `ComputerControlConsentController` delegates state to
   `AppInteractionAccessService`. `NOT_ALLOWED` fails with
   `ERROR_PERMISSION_DENIED`. `ALLOWED` skips the dialog, and `DEFAULT`
   routes through the consent-dialog flow.
2. **Concurrent-session cap.** `checkSessionCreationPreconditionsLocked()`
   first tests the constant `MAXIMUM_CONCURRENT_SESSIONS`
   (`ComputerControlSessionProcessor.java`, currently `1` in Android 17),
   which bounds how many Computer Control sessions can be live system-wide
   at once. Exceeding it returns `ERROR_SESSION_LIMIT_REACHED`.
3. **Cross-device authorization.** For cross-device requests (a
   `CompanionDeviceId` is set), `AuthenticationPolicyManager` must authorize
   the agent, or the request fails with `ERROR_PERMISSION_DENIED`.
4. **Device-locked gate.** The processor then checks the keyguard. If the
   device is locked, it rejects with `ERROR_DEVICE_LOCKED`, followed by a
   check that the caller has a visible non-toast window.
5. **Consent dialog.** If preconditions pass and consent is required, the
   processor launches `RequestComputerControlAccessActivity` via an
   `IntentSender` returned to the agent.

An `ALLOWED` consent state does not skip the preconditions in steps 2-4.
`createSession()` unconditionally re-runs
`checkSessionCreationPreconditionsLocked(request)` before it constructs the
session. So prior user consent short-circuits only the dialog.

The class header documents the role explicitly: *"This class enforces session
creation policies, such as limiting the number of concurrent..."*
(`ComputerControlSessionProcessor.java`).

Once the policy flow completes successfully, the processor constructs a
`ComputerControlSessionImpl` and gives it the request and a
`VirtualDeviceFactory`. The session impl's own constructor creates the
underlying `VirtualDevice`, the trusted `VirtualDisplay`, and the session's
virtual input devices (51.3.20). The processor then hands the
session's binder back to the caller through the original
`ComputerControlSession.Callback`.

The session limit is global, not per-agent. In Android 17 it is `1`, so the
framework admits a single Computer Control session at a time. The limit is a
defensive bound, not a tuning knob. If a request hits it, that indicates either
an agent-side leak (failure to close sessions) or a second agent that races for
control. The system declines to admit that agent without a deliberate policy
change.

### 51.3.20 ComputerControlSessionImpl: The Session Binder

`ComputerControlSessionImpl` is the actual binder object that backs
`IComputerControlSession.aidl`
(`frameworks/base/services/companion/java/com/android/server/companion/virtual/computercontrol/ComputerControlSessionImpl.java`).
It is the largest single file in the Computer Control system-server package.
Input routing, parameter validation, and lifecycle teardown dominate its size,
not business logic.

Its responsibilities, ordered by lifecycle:

- **Construction.** Receives the session request (with the calling agent's
  attribution and the requested `targetPackageNames` allowlist) and a
  `VirtualDeviceFactory` from the processor. In its own constructor it
  creates the `VirtualDevice`, the trusted `VirtualDisplay`, the
  `VirtualTouchscreen`, and `ComputerControlAccessibilityProxy`.
- **Input dispatch.** Implements `tap`, `swipe`, `longPress`, `insertText`, and
  `performAction` via `performAsyncInteraction(...)` and `AsyncInteraction`,
  routing touch gestures to `VirtualTouchscreen` and text to the IME path
  (51.3.29).
- **Display surface.** Accepts the client-supplied `Surface` via
  `initialize()` and renders the virtual display into it. In Android 17 QPR2,
  `requestScreenshot(IInteractionResultReceiver)` triggers a frame draw and
  notifies the client's `ImageReader` asynchronously (`ComputerControlSessionImpl.java:1588`).
- **Application launch.** Implements `launchApplication()` and `startShortcut()`
  after checking the package against the session's allowlist. A launch of an
  automated package by someone other than the agent surfaces
  `AutomatedAppLaunchWarningActivity` (51.3.24).
- **Stability.** Every input dispatch and app launch opens an `UnstablePeriod`
  on the system-owned `ComputerControlAccessibilityProxy` (51.3.27).
- **Mirror display.** Optionally owns an `InteractiveMirrorImpl` when
  the session requested a live view (51.3.5).
- **Lifecycle teardown.** Calls `Binder.linkToDeath()` on the agent's callback
  so an agent process crash auto-closes the session, releases the
  VirtualDevice, and clears the session's row in the
  `AutomatedPackagesRepository`.

The binder-on-binder structure is the standard AOSP pattern. The agent holds an
`IComputerControlSession` stub, and the system server holds an
`IComputerControlSessionCallback` stub. The death-link runs both ways, so
neither side can hold the other's resources after a process exit.

### 51.3.21 Virtual Input Devices: Product ID and Trusted Display

In Android 17 QPR2, `ComputerControlSessionImpl` creates a `VirtualTouchscreen`
with a fixed product ID in a Computer-Control-reserved product-ID range. This
lets the input system distinguish it from physical inputs and other virtual
displays (`ComputerControlSessionImpl.java:209,783-790`):

| Device | Product ID | Constant | Purpose |
|--------|-----------|----------|---------|
| Virtual touchscreen | `0xCC03` | `PRODUCT_ID_TOUCHSCREEN` | Tap, swipe, long-press gestures |

The constant is declared in `ComputerControlSessionImpl` (with a fixed
`VENDOR_ID` of `0x0000`). Earlier Android 17 builds also created a
`VirtualDpad` (`PRODUCT_ID_DPAD = 0xCC01`), which QPR2 removed. Rich text entry
routes through the IME integration path (51.3.29). The `0xCC` prefix carves out
a Computer-Control-reserved block inside the broader VDM virtual-input
product-ID space. See Chapter 52 for the generic `VirtualInputDevice` scheme
that hosts Computer Control's inputs.

The session's display is a **trusted** `VirtualDisplay` (created with
`VIRTUAL_DISPLAY_FLAG_TRUSTED | VIRTUAL_DISPLAY_FLAG_ALWAYS_UNLOCKED`).
After the session creates it, the session explicitly configures three behaviors
that distinguish it from a stock virtual display. These are separate calls, not
side effects of the trust flag:

1. **Animations disabled.** `setAnimationsDisabledForDisplay(...)`
   suppresses system and app animations on this display. This means the agent's
   per-action stability detection does not have to wait for animation
   completion before it reads the next state.
2. **IME hidden.** `setDisplayImePolicy(displayId, DISPLAY_IME_POLICY_HIDE)`
   keeps soft keyboards from auto-showing on the display. Text input routes
   through the `InputConnection`-based IME integration path in 51.3.29.
3. **Focus-stealing disabled.** `setCanStealTopFocusForDisplay(..., false)`
   keeps windows on the display from stealing top focus, so a pop-up cannot
   redirect the agent's subsequent inputs to an unrelated surface. Focus
   stealing is re-enabled while an interactive mirror is attached, so the
   human user's touches behave normally.

Together these turn the display into a deterministic surface the agent can
drive without the user's UX-pleasantness layer adding noise.

### 51.3.22 Session Creation Flow End-to-End

This is what happens from the agent's `requestSession()` call to a
ready-to-drive session.

```mermaid
sequenceDiagram
    participant Agent as Agent app
    participant Ext as ComputerControlExtensions
    participant VDMS as VirtualDeviceManagerService
    participant SP as ComputerControlSessionProcessor
    participant Consent as RequestComputerControlAccessActivity
    participant Impl as ComputerControlSessionImpl
    participant VD as VirtualDevice + display + inputs

    Agent->>Ext: requestSession(params, callback)
    Ext->>VDMS: requestComputerControlSession
    VDMS->>SP: process(params, attributionSource)
    SP->>SP: getUserConsent per target package
    alt consent required (DEFAULT for any target package)
        SP->>Consent: launch via IntentSender
        Consent-->>SP: Allow / Don't Allow / Always
    end
    SP->>SP: checkPreconditions: MAXIMUM_CONCURRENT_SESSIONS
    SP->>SP: checkPreconditions: cross-device auth, keyguard, visible window
    SP->>Impl: new ComputerControlSessionImpl
    Impl->>VD: create VirtualDevice + trusted display + virtual inputs
    Impl-->>Ext: onSessionCreated(binder)
    Ext-->>Agent: callback.onSessionCreated(session)
```

The consent step is conditional. An agent with **Always Allow** granted in a
prior session skips the dialog, because the stored consent record carries that
decision forward. That consent record is per-agent, per-target, and per-user. So revoking via Settings
sends the next request back through the dialog path. The agent does not notice
this on the request itself. It simply observes the dialog appear or not.

Once `onSessionCreated` fires, the agent owns a binder it can call repeatedly
without round-tripping through the processor. Each input call goes
agent → `ComputerControlSessionImpl` directly; the processor is only
consulted at session creation.

### 51.3.23 Error Codes and Session Constraints

Session creation returns one of three error codes when it fails. The
constants live in the public extension API at
`frameworks/base/core/java/android/companion/virtual/computercontrol/ComputerControlSession.java`:

| Code | Value | Condition |
|------|-------|-----------|
| `ERROR_SESSION_LIMIT_REACHED` | 1 | Too many active Computer Control sessions system-wide |
| `ERROR_DEVICE_LOCKED` | 2 | Keyguard is up at session-creation time |
| `ERROR_PERMISSION_DENIED` | 3 | Per-session consent denied by the user |

These are defined alongside `ERROR_UNKNOWN` (0) in `ComputerControlSession.java`.

The three errors map cleanly to the three policy checks in
`ComputerControlSessionProcessor` (51.3.19): one error per policy. An agent
implementing robust retry logic distinguishes them by behavior:

- `ERROR_SESSION_LIMIT_REACHED` is transient — wait and retry.
- `ERROR_DEVICE_LOCKED` is user-blocked — prompt the user to unlock; retry
  on screen-on.
- `ERROR_PERMISSION_DENIED` is durable for the request. Escalate to the user
  through the agent's own UX before the agent requests again. Note that
  re-requesting too aggressively will surface to the user as harassment.

The device-locked gate is checked at creation, not maintained for the session
lifetime. An agent with a session open before the screen locks keeps the
session; the agent simply cannot perform actions on the locked screen until
unlock. Tearing the session down on lock would race with foreground-app
behavior and break agents that legitimately span a brief screen-off.

### 51.3.24 The Consent Activity Flow

The per-session consent dialog is `RequestComputerControlAccessActivity`
(`frameworks/base/packages/VirtualDeviceManager/src/com/android/virtualdevicemanager/RequestComputerControlAccessActivity.java`).
It is a platform-signed activity inside the VDM platform package. The agent
cannot launch it directly. It is launched only via the `IntentSender` that the
processor returns when consent is missing.

The dialog presents three choices:

- **Allow** — grant consent for this session only
  (`RequestComputerControlAccessFragment.java:177-183`). Under
  `computer_control_per_app_consent_v2`,
  `ComputerControlConsentManager.setUserConsent(...)` sets `DEFAULT`, which maps
  to `ACCESS_FLAG_ONE_TIME` in `AppInteractionAccessService` or remains `DEFAULT`
  in `ComputerControlDataStore`.
- **Don't Allow** — deny the request
  (`RequestComputerControlAccessFragment.java:191-201`). The processor returns
  `ERROR_PERMISSION_DENIED` to the caller, and three consecutive denials under
  `computer_control_per_app_consent_v2` persist `NOT_ALLOWED`.
- **Always Allow** — persist `ALLOWED` through
  `ComputerControlConsentManager.setUserConsent(...)` for that agent and target
  package (`RequestComputerControlAccessFragment.java:185-189`).
  `ComputerControlConsentController` stores the grant in
  `AppInteractionAccessService` or `ComputerControlDataStore`, so future
  `requestSession()` calls for that target skip the dialog.

The activity carries `android:filterTouchesWhenObscured="true"` — the same
anti-tapjacking flag used by `RequestPermissionActivity` — so that an overlay
window cannot pass touches through to the consent buttons. This matters
because a Computer Control consent grant is particularly attractive to a
tapjacking adversary. A successful grant lets the adversary's agent drive the
user's other apps from inside a sanctioned session.

Consider the case where the *user or another app* launches a package that a
Computer Control session is currently driving. Then the system surfaces
`AutomatedAppLaunchWarningActivity`
(`frameworks/base/packages/VirtualDeviceManager/src/com/android/virtualdevicemanager/AutomatedAppLaunchWarningActivity.java`).
It warns them that the app is under automation. The warning names the automating
package and offers to stop the automation.

The warning is deliberately
suppressed when the agent itself initiates the launch.
`AutomatedPackagesRepository.createAutomatedAppLaunchWarningIntent()` returns
no intent when the calling package is the session's own device owner. So the
warning protects the user from unknowingly stepping into an automated app. It
does not apply to the agent's sanctioned launches.

### 51.3.25 AppOps and Per-Session Tracking

Earlier builds used the AppOps system to track per-package consent state via
`OP_COMPUTER_CONTROL` (`OPSTR_COMPUTER_CONTROL`) in
`frameworks/base/core/java/android/app/AppOpsManager.java`:

```java
@Deprecated
@Hide
public static final int OP_COMPUTER_CONTROL = AppOpEnums.APP_OP_COMPUTER_CONTROL;
```

Earlier builds checked `OP_COMPUTER_CONTROL` via `noteOpNoThrow`, where
`MODE_ALLOWED` skipped the dialog unless per-app consent applied. In Android 17
QPR2, `AppOpsManager.java:3926-3931` deprecates `OP_COMPUTER_CONTROL` in favor
of `AppInteractionAccessService`. Under `computer_control_per_app_consent_v2` and
`computer_control_consent_migration`
(`frameworks/base/core/java/android/companion/virtual/flags/flags.aconfig:133,372`),
`ComputerControlSessionProcessor` calls
`ComputerControlConsentController.getUserConsent()` per target. `NOT_ALLOWED`
fails with `ERROR_PERMISSION_DENIED`, `ALLOWED` skips the dialog, and `DEFAULT`
launches the consent flow. When `appInteractionAccessControlEnabled()` or
`computerControlConsentMigration()` is off, `ComputerControlConsentController`
reads and writes per-target consent in `ComputerControlDataStore`
(`ComputerControlConsentController.java:124-168`).

`createSession()` still evaluates the preconditions regardless of prior consent.
They are the concurrent-session cap, cross-device auth, keyguard, and the
visible-window check. Returning the consent state as an int lets the processor
branch without catching `SecurityException`.

Rather than checking a global AppOp via `noteOp`, QPR2 manages tri-state
`(agent, target)` consent through `ComputerControlConsentManager`
(`frameworks/base/core/java/android/companion/virtual/computercontrol/ComputerControlConsentManager.java`).
This design provides two key properties:

- **Revocability.** A user can switch an agent-target pair to `DEFAULT` or
  `NOT_ALLOWED` in Settings via
  `ComputerControlConsentManager.setUserConsent()`. Subsequent
  `requestSession()` calls then prompt again or fail with
  `ERROR_PERMISSION_DENIED`.
- **Per-target persistence.** `ComputerControlConsentController` stores each
  decision as `AppInteractionManager` access flags in
  `AppInteractionAccessService` or XML entries in `ComputerControlDataStore`,
  retiring `OP_COMPUTER_CONTROL` `noteOp` tracking.

The matching permission `android.permission.ACCESS_COMPUTER_CONTROL`
(`frameworks/base/core/res/AndroidManifest.xml`) has protection level
`internal|privileged` and is itself gated by the
`android.companion.virtualdevice.flags.computer_control_access` feature flag.
This means only privileged (preinstalled) agents can *request* a Computer
Control session in the first place. The per-target consent layer
(`ComputerControlConsentManager` backed by `AppInteractionAccessService` or
`ComputerControlDataStore`) adds user-facing control on top of that
platform-level gate. The two together implement defense in depth. A
non-privileged third-party app cannot even ask, and a privileged agent cannot
grant itself.

### 51.3.26 Anti-Tampering Mechanisms

The threat model around Computer Control assumes that a malicious app could
attempt three attacks. Attack (a) tricks a user into granting Computer
Control consent. Attack (b) hijacks an already-granted session. Attack (c)
rides a granted session into apps the user did not intend to expose. The
framework defends each with a distinct mechanism:

1. **FilterTouches on consent activities.** Both
   `RequestComputerControlAccessActivity` and
   `AutomatedAppLaunchWarningActivity` are declared with a FilterTouches theme
   (`Theme.RequestComputerControlAccessActivity.FilterTouches` /
   `Theme.AutomatedAppLaunchWarningActivity.FilterTouches` in the VDM
   `res/values/themes.xml`, each setting `android:filterTouchesWhenObscured`).
   An overlay window therefore cannot pass touches through to the consent
   buttons. This blocks the classic
   tapjacking attack against permission dialogs — the same pattern that
   surfaced through `SYSTEM_ALERT_WINDOW` abuse in earlier Android releases.
2. **Per-session package allowlist.** `ComputerControlSessionImpl` rejects
   an agent's `launchApplication(packageName)` unless `packageName` was
   declared in `targetPackageNames` at session creation (the constructor
   copies them into `mAllowlistedPackages`). A Computer Control session that
   opened a messaging app cannot later launch a banking app inside
   the same session. `ComputerControlAllowlistController` operates one level
   up. It is the device-wide policy that validates the agent
   (`isPackageAllowedToCreateSession`) and target packages
   (`isPackageAutomatable`) before the session is created at all.
3. **Automated-app warning for the user.** When the user or another app
   launches a package that a session is currently driving, the system
   shows `AutomatedAppLaunchWarningActivity` (51.3.24). The warning tells them
   the app is under automation and offers to stop it. The warning does not
   appear when the agent itself initiates the launch.
4. **Binder death monitoring.** `ComputerControlSessionImpl` calls
   `Binder.linkToDeath()` on the agent's callback binder. If the agent
   process is killed, the system auto-closes the session and releases the
   `VirtualDevice`. The cause can be the oom-killer, a swipe by the user in
   Recents, or a crash. This prevents a long-lived orphan session from
   continuing to drive the device after its operator has gone away.

The mechanisms compose. An attacker might bypass tapjacking protection on
the consent activity (mechanism 1) and obtain a session. The activity
allowlist (mechanism 2) would still block the attacker from expanding the
session's reach.

A user might wander into an app that the session was silently driving. The
user would be warned and offered a stop button (mechanism 3). If the implant
process of an attacker died, the session would be released immediately
(mechanism 4).

### 51.3.27 Stability Detection via the Accessibility Proxy

In Android 17 QPR2, `ComputerControlAccessibilityProxy` lives inside
`system_server` (`services/companion/java/com/android/server/companion/virtual/computercontrol/ComputerControlAccessibilityProxy.java`)
and owns a `StabilitySignalTracker`. It decides when the UI has *settled* after
an injected event and notifies the client over `IStabilityListener.aidl`.

The decision is timeout-based. The agent registers a listener with a caller
chosen `Duration`:

```java
// frameworks/base/core/java/android/companion/virtual/computercontrol/ComputerControlSession.java

public interface StabilityListener {
    void onSessionStable();
    default void onSessionUnstable(@UnstableReason int reason) {}
}

public void setStabilityListener(
        @NonNull Duration duration, @NonNull Executor executor,
        @NonNull StabilityListener listener);
public void clearStabilityListener();
```

The tracker watches two streams of evidence: accessibility events from
the controlled apps (`onAccessibilityEvent`) and a first-frame signal
(`onFirstFrameReceived`). Each input dispatch, app launch, or caller
interaction calls `resetStabilityState(reason)` with an `@UnstableReason`.
This call restarts the quiet period. When no further events arrive for the
configured `duration`, the tracker fires `onSessionStable()`. While the UI
churns, the tracker reports `onSessionUnstable(reason)`. The agent then knows
*why* the screen is not yet settled (for example, a caller interaction or an
in-flight launch).

The timeout is caller-supplied, not a fixed per-event-class constant. So an
agent can tune it: short for snappy single-tap flows, longer for
cold-start app launches. The framework merely emits the signal. The agent
chooses whether to wait for `onSessionStable()` (for instance, before it
captures a post-action screenshot) or to proceed immediately.

### 51.3.28 AutomatedPackagesRepository and Launcher Indicators

`AutomatedPackagesRepository`
(`frameworks/base/services/companion/java/com/android/server/companion/virtual/computercontrol/AutomatedPackagesRepository.java`)
maintains the system-wide set of packages currently being driven by a
Computer Control session. It serves two consumers:

1. **Launchers** register an `IAutomatedPackageListener` to learn which
   app icons should display an "agent is driving this app" indicator.
   The indicator is a UI affordance, not a security boundary; it tells the
   user *which* app the agent is currently controlling at a glance.
2. **System UI** uses the same data to render the global "agent active"
   status icon and to route notifications about automated activity.

The repository fires
`onAutomatedPackagesChanged(String automatingPackage, List<String> automatedPackages, UserHandle user)`
whenever the set transitions. The call tells listeners which agent is
automating which packages, for which user. Each `ComputerControlSessionImpl` registers its
allowlisted packages on session start and unregisters them on session close.
The repository reference-counts each package. So it only exits the "automated"
state when the last referring session closes. This is robust to a future
increase in `MAXIMUM_CONCURRENT_SESSIONS` above its current value of `1`.

This is the user-transparency contract the framework commits to. An
automated app is always visually distinguishable from a user-driven one.
This holds even when the agent and the user interleave control through the
interactive mirror (51.3.13). The user is never left guessing whether
something happening on screen was their tap or the agent's.

### 51.3.29 IME Integration: IRemoteComputerControlInputConnection

When the typing path is enabled, `insertText()` must route text into the
focused input field through the standard IME pipeline. This way, input
validation, autocorrect, password masking, and accessibility events all
fire the same way as for a soft-keyboard tap. The mechanism is
`IRemoteComputerControlInputConnection.aidl`
(`frameworks/base/core/java/com/android/internal/inputmethod/IRemoteComputerControlInputConnection.aidl`).

The flow:

- The agent calls `ComputerControlSession.insertText(text, replaceExisting, commit)`.
- The call arrives at `ComputerControlSessionImpl` on the system-server side.
- The impl looks up the `IRemoteComputerControlInputConnection` for the
  session's display in
  `InputMethodManagerService.UserData.mComputerControlInputConnectionMap`
  (`frameworks/base/services/core/java/com/android/server/inputmethod/InputMethodManagerService.java`),
  keyed by the client's self-reported display ID.
- The remote connection wraps the focused window's `InputConnection`. The
  interface exposes `commitText()`, `replaceText()`, `sendKeyEvent()`, and
  `performEditorAction()`. The method `insertText()` calls `replaceText()`
  when `replaceExisting` is set, `commitText()` otherwise, and
  `performEditorAction()` when `commit` is true. These are the same methods
  a soft keyboard would use.
- The target app sees text arrive through its normal `InputConnection`
  callback, indistinguishable in shape from a soft-keyboard caller.

Keying the map by display ID matters because each Computer Control session
owns its own trusted display. In Android 17 `MAXIMUM_CONCURRENT_SESSIONS` is
`1`, so a single session is live at a time. The display ID still disambiguates
which session's text routes where. It also keeps the design ready for a
larger cap.

`insertText()` is `InputConnection`-only. If no
`ComputerControlInputConnectionData` is registered for the session's display
(no focused editor has started input there), the call logs an error and is
dropped. The error reads *"Unable to insert text: No input connection..."*. There is
no key-event fallback, and QPR2 removed `VirtualDpad` altogether; an agent
that wants text to land must first focus an editable field.

### 51.3.30 Feature Flag Set

Computer Control ships gated behind aconfig flags in the `virtual_devices`
namespace (`frameworks/base/core/java/android/companion/virtual/flags/flags.aconfig`).
In Android 17 QPR2, the key Computer Control flags include:

| Flag | Gates |
|------|-------|
| `computer_control_access` | Core feature: `ACCESS_COMPUTER_CONTROL` and session API |
| `computer_control_per_app_consent_v2` | Tri-state per-target-app consent flow |
| `computer_control_consent_migration` | Consent migration to `AppInteractionAccessService` |
| `computer_control_allowlist_from_allowlist_manager` | Allowlists via `AllowlistManager` (`allowlist/AllowlistManagerBackend.java`) |
| `computer_control_disable_device_config` | Disables legacy `DeviceConfigAllowlistBackend` |
| `computer_control_start_shortcut` | `ComputerControlSession.startShortcut()` support |
| `computer_control_cross_device_notifications` | Cross-device peripheral session notifications (1-hour TTL) |
| `computer_control_cross_device_authentication` | Cross-device authentication via `CrossDeviceAuthenticatedMessage` |
| `computer_control_support_v5` | Computer Control v5 API surface (`flags.aconfig:162`) |
| `computer_control_require_v5` | Minimum extension target version 5 (`flags.aconfig:230`) |
| `computer_control_v6` / `computer_control_v7` | Computer Control v6 and v7 API surfaces |
| `computer_control_from_virtual_devices` / `_from_service_bindings` | Session creation from `VirtualDevice` owners or service bindings |

A device can ship Computer Control's core surface (`computer_control_access`
on) and need not commit to every policy layer. This is useful for staged
rollout, where the per-app consent model and the assistant-role requirement
land incrementally. Conversely, a device can ship with all flags on for a full
posture from day one.

The flag set is also useful as a roadmap reading. A reader who finds Computer
Control at an unfamiliar stage of evolution can inspect which flags are on
(`adb shell device_config get virtual_devices <flag_name>`). This shows which
features the running device actually supports, independent of what the API
surface advertises.

### 51.3.31 Companion-Device-Subsystem Anchoring

Computer Control is implemented as a subsystem **of** VirtualDeviceManager,
not alongside it. Three architectural consequences follow:

1. **Code location.** The server-side classes live under
   `frameworks/base/services/companion/` (the VDM service tree), not under
   `frameworks/base/services/core/`. The package path embeds
   `virtual/computercontrol/` to make the subordination explicit at the
   filesystem level.
2. **Lifecycle owner.** `VirtualDeviceManagerService` owns the
   `ComputerControlSessionProcessor` instance and the
   `AutomatedPackagesRepository`. When VDM tears down,
   Computer Control state tears down with it. An example is when the last
   virtual device is released and VDM enters its idle path. Computer Control cannot
   outlive its parent.
3. **Reuse of VDM primitives.** Computer Control does not invent its own
   display, input, or surface-capture stack. It composes the existing VDM
   primitives (`VirtualDevice`, `VirtualDisplay`, `VirtualTouchscreen`) under
   a Computer-Control-specific session policy. The Computer Control additions
   are narrow. They are the trust-flag combination on the display and the fixed
   product ID on `VirtualTouchscreen` (51.3.21). They also include the
   session-scoped consent and access tracking (51.3.24–51.3.25) and the
   accessibility-proxy stability detector (51.3.27).

Chapter 52 walks the general VDM machinery. It covers how a `VirtualDevice` is
constructed and registered, and how virtual displays surface into
WindowManager. It also covers how virtual input events dispatch through
`InputDispatcher`. Last, it describes how the broader companion-device
ecosystem (BLE associations, remote device authentication) sits alongside
VDM. A reader interested in *how*
the trusted `VirtualDisplay` is wired into WindowManager and *what*
WindowManager does differently on it should follow that cross-reference.
A reader interested in *why* Computer Control composes those primitives the
way it does, and what user-transparency contracts the composition enforces,
stays in this chapter.

### 51.3.32 Known Consumers

The first widely-shipped consumer of Computer Control is the **Gemini in
Android** assistant. The internal codename for the agent loop is **Bonobo**
(the log prefix `#bnb#` appears in app traces). The agent runs in the AGSA
process (`com.google.android.googlequicksearchbox`). It consumes the
AOSP-public Computer Control API documented in this chapter.

AOSP itself
does not ship a Computer Control agent —
`frameworks/base/libs/computercontrol/` and the system-server package
described above are framework code, not application code. The agent is
GMS-side and is not part of this checkout. Its existence as the first
production Computer Control consumer shaped the API's current
surface.

Two patterns observable in the Gemini consumer are worth surfacing for any
new Computer Control agent:

- **Dual-path fallback with AppFunctions.** The agent declares two
  `<uses-library>` entries in its manifest,
  `com.android.extensions.appfunctions` and
  `com.android.extensions.computercontrol`. It prefers AppFunctions
  (the structured-API path of section 51.2) for apps that publish
  `AppFunctionService`-backed functions. For apps that do not, it falls back
  to Computer Control. The same agent can drive both because the two
  frameworks compose at the SDK extension level. An agent links both and
  queries `AppFunctionManager` first, and uses Computer Control for the
  apps where function discovery returns empty.
- **Live mirror as the user-trust surface.** The agent renders the
  `InteractiveMirror` (51.3.5) inside its chat UI. This way the user
  watches the actions in real time and can hand control back at any
  moment via the touch-forwarding path. This matches the framework's
  intent: Computer Control does not make the live view *optional*, it
  makes the absence of one the unusual case. An agent that runs Computer
  Control without a visible mirror is one the user is right to be
  suspicious of.

How the Bonobo agent loop composes with the Computer Control API
documented in this chapter. The agent itself is GMS-side; the framework
on the right is AOSP.

```mermaid
sequenceDiagram
    participant Bonobo as Bonobo agent in AGSA
    participant Server as Gemini server
    participant Session as ComputerControlSession (51.3.3)
    participant Mirror as MirrorView in chat UI (51.3.5)

    loop until task complete or HAND_OVER
        Bonobo->>Session: requestScreenshot()
        Session-->>Bonobo: PNG bytes
        Bonobo->>Server: upload screenshot over ProcessQuery stream
        Server-->>Bonobo: action TAP / SCROLL / GO_BACK / INSERT_TEXT / WAIT / HAND_OVER
        alt action is HAND_OVER
            Bonobo->>Session: handOverApplications
        else other action
            Bonobo->>Session: tap / swipe / insertText / performAction
        end
        Session->>Mirror: render updated frame
        Mirror-->>Bonobo: optional user touch forwarded back
    end
```

The loop terminates when the server responds with `HAND_OVER` or when the
user takes manual control via the mirror. The action vocabulary
(`TAP`, `SCROLL`, `GO_BACK`, `INSERT_TEXT`, `WAIT`, `HAND_OVER`) maps
one-to-one onto the `ComputerControlSession` methods documented in 51.3.3
and the navigation `performAction` codes. The agent does not synthesize
inputs that the framework does not expose. The agent can issue every action
that the framework accepts.

The bidirectional `ProcessQuery`
stream is the gRPC channel the agent uses to upload screenshots and
receive actions. That stream is GMS-side and not part of this checkout.
Its shape still matters, because it explains the **server-driven** nature of
the loop. The agent is a thin executor that asks the server what to do
next after every observation.

Beyond Gemini, Computer Control ships first on the highest-end Pixel
and Galaxy devices and broadens as the feature flags above ramp. New
consumers of Computer Control should expect the API surface to
remain stable along the lines described in this chapter. The policy
layer (which flags are on by default) continues to tighten.

### 51.3.33 Android 17 Security and Capability Changes

Computer Control shipped (flag-gated) in Android 16, but Android 17 reworked several parts of
it. This is the "substantially expanded and reworked" of the section opener:

- **Permission hardening.** The gating permission `ACCESS_COMPUTER_CONTROL` moved from 16's
  `internal|knownSigner` (cert-pinned through `config_accessComputerControlKnownSigners`) to 17's
  `internal|privileged` (`core/res/AndroidManifest.xml:9801`), backed by a
  `privapp-permissions-platform.xml` entry. The change is from signer-pinning to the privileged-app
  allowlist model. A new signature permission `MANAGE_COMPUTER_CONTROL_CONSENT`
  (`AndroidManifest.xml:9807`) guards the consent-management surface.
- **Per-app consent.** The consent model moved from 16's session/global `computer_control_consent`
  flag to 17's per-target-app consent (`computer_control_per_app_consent_v2`, migrating to
  `AppInteractionAccessService` under `computer_control_consent_migration`). The
  user now grants or denies an agent's access *per target app*, not once for a whole
  session. The grant is recorded against `OPSTR_COMPUTER_CONTROL`
  (`"android:computer_control"`) and `AppInteractionAccessService`.
- **Audio capture and injection.** New server components `ComputerControlAudioCapture` and
  `ComputerControlAudioInjector` (backed by a `VirtualAudioDevice` created in
  `ComputerControlSessionImpl`) let a session capture and inject audio on its virtual device.
  This capability is absent in 16. It extends the agent's observe/act loop past screen and input.
- **The "observe" half made explicit.** Android 17 added `getAccessibilityWindows()` so agents
  could read structured UI alongside screenshots, and QPR2 replaced it with asynchronous
  `requestUiSnapshot()` (`core/java/android/companion/virtual/computercontrol/ComputerControlSession.java:841-879`).
  Server-side, `ComputerControlSessionImpl.requestUiSnapshot()` (`:1930-1947`) reads
  `mA11yProxy.getWindows()` from the system-owned `ComputerControlAccessibilityProxy` (51.3.27).
  `getAccessibilityWindows()` (`:1218-1223`, and extension
  `libs/computercontrol/.../ComputerControlSession.java:877-879`) is now `@Deprecated` and
  unconditionally returns `Collections.emptyList()`.

### 51.3.34 Android 17 QPR2 Updates: Async Interactions, System Proxy, and Cross-Device Controls

Android 17 QPR2 refactors Computer Control's execution model, ownership
boundaries, and cross-device security:

- **Asynchronous interactions (`AsyncInteraction`).** Input APIs (`tap`, `swipe`,
  `longPress`, `insertText`, `performAction`) and `handOverApplications()` now
  take a `CancellationSignal`, `Executor`, and `OutcomeReceiver`
  (`ComputerControlSession.java:921-1060`). Server-side,
  `ComputerControlSessionImpl.performAsyncInteraction()`
  (`ComputerControlSessionImpl.java:2461-2560`) serializes execution so at most
  one `AsyncInteraction` runs at a time. Starting a new interaction cancels any
  in-flight interaction after checking local policy, waking the display, and
  checking remote policy.
- **Async `requestScreenshot()`, `requestUiSnapshot()`, and `startShortcut()`.**
  `requestScreenshot()` replaces the deprecated synchronous `getScreenshot()`
  with a one-shot async callback and `ScreenshotException` codes
  (`ComputerControlSession.java:656-822`). `requestUiSnapshot()` returns a
  structured `ComputerControlUiSnapshot` (`:841-879`). `startShortcut()`
  (`:530-545`, gated by `computer_control_start_shortcut`) launches pinned or
  dynamic app shortcuts via `LauncherAppsServiceInternal`
  (`ComputerControlSessionImpl.java:1023-1039`).
- **System-owned `ComputerControlAccessibilityProxy` and display checks.** The
  `VirtualDevice` (`ComputerControlSessionImpl.java:737-740`, using
  `AttributionSource.myAttributionSource()`) and accessibility proxy (`:809-810`)
  now belong to `system_server` rather than the agent process. In Window
  Manager, `DisplayLaunchPermissionChecker`
  (`services/core/java/com/android/server/wm/DisplayLaunchPermissionChecker.java:206-220`)
  queries `VirtualDeviceManagerInternal.getComputerControlSessionOwnerForDisplay()`
  so display launch checks still recognize the original session owner UID.
- **Cross-device notifications and authentication.**
  `ComputerControlCrossDeviceHostController` serializes active and closed session
  state with `CrossDeviceAuthenticatedMessage` under
  `computer_control_cross_device_authentication`. On the peripheral device,
  `ComputerControlPeripheralNotificationController` enforces a 1-hour pending TTL
  (`ENTRY_TTL_MS = 3600000L`) and a 20-entry cap (`MAX_PENDING_NOTIFICATIONS = 20`)
  under `computer_control_cross_device_notifications`.
- **Allowlist and consent migration.** Under
  `computer_control_allowlist_from_allowlist_manager`,
  `AllowlistManagerBackend` reads three `AllowlistManager` lists
  (`ALLOWLIST_ID_COMPUTER_CONTROL_INTERACTOR`, `ALLOWLIST_ID_COMPUTER_CONTROL`,
  and `ALLOWLIST_ID_COMPUTER_CONTROL_DENIED_TARGETS`). Under
  `computer_control_consent_migration`, `ComputerControlConsentController`
  (`ComputerControlConsentController.java:369-420`) delegates per-app user
  consent to `AppInteractionAccessServiceInterface`. Version gates
  (`computer_control_support_v5`, `computer_control_require_v5`,
  `computer_control_v6`, `computer_control_v7`) govern extension compatibility.

- **VirtualDeviceManager visibility, default device ID, and service-binding association.**
  Three `cp4a`-enabled `android.companion.virtualdevice.flags` rules govern how
  Computer Control virtual devices appear in
  `frameworks/base/services/companion/java/com/android/server/companion/virtual/VirtualDeviceManagerService.java`.
  `normalize_computer_control` (`:767-780`) hides `DEVICE_PROFILE_COMPUTER_CONTROL`
  devices in `isDeviceVisibleToUid()` unless the caller holds
  `ACCESS_ALL_VIRTUAL_DEVICES` or is Recents.
  `computer_control_default_device_id` (`:1155-1158`) makes
  `getContextDeviceIdForDisplayId()` return `Context.DEVICE_ID_DEFAULT` for
  Computer Control displays. `computer_control_from_service_bindings` (`:1491`)
  extends `isUidAssociatedWithDevice()` to UIDs with an active service binding or
  content-provider use (`hasServiceBindingOrProviderUse()`) to the device owner.
- **Dynamic target addition and source-device info.**
  `ComputerControlSession.addPackagesForAutomation()`
  (`ComputerControlSession.java:1361`) uses
  `frameworks/base/core/java/android/companion/virtual/computercontrol/ITargetPackagesAdditionCallback.aidl:26`
  to stream pending consent `IntentSender`s, successes, and failures.
  `frameworks/base/core/java/android/security/authenticationpolicy/extensions/ComputerControlSourceDeviceInfo.aidl`
  adds a parcelable extension to `CrossDeviceAuthenticatedMessage` carrying
  originating-device eligibility and error details.

---

## 51.4 OnDeviceIntelligence

The OnDeviceIntelligence (ODI) framework provides a system-level API for
running large ML models (including LLMs) in a sandboxed process. It is
designed around the principle that model weights and inference logic should
never be directly accessible to the calling app.

**Source tree:**

```
frameworks/base/packages/NeuralNetworks/
    framework/platform/java/android/app/ondeviceintelligence/
        OnDeviceIntelligenceManager.java        -- Client API
        Feature.java                            -- Model feature descriptor
        FeatureDetails.java                     -- Feature metadata
        InferenceInfo.java                      -- Inference statistics
        ProcessingCallback.java                 -- Non-streaming result callback
        StreamingProcessingCallback.java        -- Streaming result callback
        OnDeviceIntelligenceException.java      -- Typed errors
        TokenInfo.java                          -- Token-level information
        GatewaySession.java                     -- Direct Binder gateway session (17 QPR2)
        embedding/EmbeddingModel.java           -- Typed embedding model
        imagedescription/ImageDescriptionModel.java -- Typed image-description model
        contentprotection/ContentProtectionModel.java -- Sensitive-content scan model
        ...
    framework/platform/java/android/service/ondeviceintelligence/
        OnDeviceSandboxedInferenceService.java  -- Isolated inference service
        OnDeviceIntelligenceService.java        -- Non-isolated counterpart
        OnDeviceIntelligenceGatewayService.java -- OEM AI Gateway service (17 QPR2)
        ...
    service/platform/java/com/android/server/ondeviceintelligence/
        OnDeviceIntelligenceManagerService.java -- SystemService
        RemoteOnDeviceSandboxedInferenceService.java
        RemoteOnDeviceIntelligenceService.java
        ServiceConnector.java
        InferenceInfoStore.java
        ...
```

### 51.4.1 Architecture

```mermaid
graph TB
    subgraph "Calling App"
        APP["App with<br/>USE_ON_DEVICE_INTELLIGENCE"]
        ODIM[OnDeviceIntelligenceManager]
    end

    subgraph "system_server"
        ODIMS[OnDeviceIntelligenceManagerService]
        RODI[RemoteOnDeviceIntelligenceService]
        RODSI[RemoteOnDeviceSandboxedInferenceService]
    end

    subgraph "OEM Intelligence Process"
        ODIS[OnDeviceIntelligenceService]
        STORAGE[Storage / Model Files]
    end

    subgraph "Isolated Process (android:isolatedProcess=true)"
        ODSIS[OnDeviceSandboxedInferenceService]
        MODEL[ML Model Runtime]
    end

    APP --> ODIM
    ODIM -- "Binder" --> ODIMS
    ODIMS --> RODI
    ODIMS --> RODSI
    RODI -- "bind" --> ODIS
    RODSI -- "bind (isolated)" --> ODSIS
    ODIS -- "file descriptors" --> ODSIS
    ODSIS --> MODEL
```

### 51.4.2 The Client: OnDeviceIntelligenceManager

The manager is a `@SystemApi` service requiring `USE_ON_DEVICE_INTELLIGENCE`:

```java
// frameworks/base/packages/NeuralNetworks/framework/platform/java/
//   android/app/ondeviceintelligence/OnDeviceIntelligenceManager.java

@SystemApi
@SystemService(Context.ON_DEVICE_INTELLIGENCE_SERVICE)
public final class OnDeviceIntelligenceManager {
```

Key operations:

| Method | Purpose |
|--------|---------|
| `getVersion()` | Query remote implementation version |
| `getRemoteServicePackageName()` | Get the OEM package providing inference |
| `listFeatures()` | List available ML features/models |
| `getFeature()` | Get details of a specific feature |
| `requestFeatureDownload()` | Trigger model download |
| `processRequest()` | Non-streaming inference request |
| `processRequestStreaming()` | Streaming (token-by-token) inference |
| `requestTokenInfo()` | Token counting/analysis |
| `registerInferenceServiceLifecycleListener()` | Model load/unload notifications |

### 51.4.3 The Sandboxed Inference Service

The actual inference runs in an isolated process:

```java
// frameworks/base/packages/NeuralNetworks/framework/platform/java/
//   android/service/ondeviceintelligence/OnDeviceSandboxedInferenceService.java

@SystemApi
public abstract class OnDeviceSandboxedInferenceService extends Service {
    public static final String SERVICE_INTERFACE =
            "android.service.ondeviceintelligence.OnDeviceSandboxedInferenceService";
```

The manifest declares:
```xml
<service android:name=".SampleSandboxedInferenceService"
         android:permission="android.permission.BIND_ON_DEVICE_SANDBOXED_INFERENCE_SERVICE"
         android:isolatedProcess="true">
</service>
```

The `isolatedProcess="true"` flag means the service:

- Has no network access
- Has no access to the app's data directory
- Cannot access content providers
- Can only receive file descriptors passed explicitly by the system

Model weights reach the isolated process through `ParcelFileDescriptor`
objects passed by the `OnDeviceIntelligenceService` (the non-isolated
companion).

### 51.4.4 Dual-Service Architecture

ODI employs a two-service architecture:

```mermaid
graph LR
    subgraph "Normal Process"
        ODIS["OnDeviceIntelligenceService<br/>(has storage access)"]
    end
    subgraph "Isolated Process"
        ODSIS["OnDeviceSandboxedInferenceService<br/>(no storage, no network)"]
    end
    ODIS -- "ParcelFileDescriptor<br/>(model weights)" --> ODSIS
    ODIS -- "RemoteStorageService<br/>(read-only file access)" --> ODSIS
```

1. **OnDeviceIntelligenceService** -- runs in the OEM's normal process with
   full storage access. Handles model management, downloads, and serves model
   files to the isolated process.

2. **OnDeviceSandboxedInferenceService** -- runs in an isolated process.
   Performs actual inference. Receives model weights only through file
   descriptors. This design ensures that even a compromised inference engine
   cannot exfiltrate model weights or user data.

### 51.4.5 Model Lifecycle Events

The framework supports model load/unload broadcast notifications:

```java
// OnDeviceSandboxedInferenceService.java

public static final String MODEL_LOADED_BROADCAST_INTENT =
    "android.service.ondeviceintelligence.MODEL_LOADED";
public static final String MODEL_UNLOADED_BROADCAST_INTENT =
    "android.service.ondeviceintelligence.MODEL_UNLOADED";
```

### 51.4.6 The System Service

`OnDeviceIntelligenceManagerService` extends `SystemService` and runs under
the SYSTEM user (not per-user), since ML models may have high memory
footprint:

```java
// frameworks/base/packages/NeuralNetworks/service/platform/java/
//   com/android/server/ondeviceintelligence/OnDeviceIntelligenceManagerService.java

public class OnDeviceIntelligenceManagerService extends SystemService {
    private static final String NAMESPACE_ON_DEVICE_INTELLIGENCE = "ondeviceintelligence";
    private static final long MAX_AGE_MS = TimeUnit.HOURS.toMillis(3);
    ...
```

The service maintains connection state to both remote services and handles:

- Permission enforcement (only apps with `USE_ON_DEVICE_INTELLIGENCE`)
- Configuration via `DeviceConfig` namespace `ondeviceintelligence`
- `InferenceInfoStore` for tracking inference statistics
- Temporary service overrides for testing

### 51.4.7 InferenceInfo

The framework introduces `InferenceInfo` for providing performance metadata:

```java
// OnDeviceIntelligenceManager.java

public static final String KEY_REQUEST_INFERENCE_INFO = "request_inference_info";
```

When requested, the callback receives `InferenceInfo` containing timing and
throughput metrics from the inference run.

### 51.4.8 Feature Discovery and Download

The feature lifecycle follows a discover-download-use pattern:

```mermaid
sequenceDiagram
    participant App
    participant Manager as OnDeviceIntelligenceManager
    participant Service as ManagerService
    participant OEM as OnDeviceIntelligenceService
    participant Sandbox as SandboxedInferenceService

    App->>Manager: listFeatures(executor, callback)
    Manager->>Service: IPC
    Service->>OEM: listFeatures()
    OEM-->>App: List<Feature>

    App->>Manager: getFeatureDetails(feature, executor, callback)
    Manager->>Service: IPC
    Service->>OEM: getFeatureDetails()
    OEM-->>App: FeatureDetails (status, size, etc.)

    App->>Manager: requestFeatureDownload(feature, cancel, executor, callback)
    Manager->>Service: IPC
    Service->>OEM: requestFeatureDownload()
    OEM-->>App: onDownloadStarted(bytesToDownload)
    OEM-->>App: onDownloadProgress(bytesDownloaded)
    OEM-->>App: onDownloadCompleted(downloadParams)

    App->>Manager: processRequest(feature, request, cancel, executor, callback)
    Manager->>Service: IPC
    Service->>Sandbox: processRequest()
    Sandbox-->>App: onResult(response)
```

The `DownloadCallback` interface provides fine-grained progress:

```java
// OnDeviceIntelligenceManager.java

public void requestFeatureDownload(@NonNull Feature feature,
        @Nullable CancellationSignal cancellationSignal,
        @NonNull @CallbackExecutor Executor callbackExecutor,
        @NonNull DownloadCallback callback) {
```

Download failure reasons include:

- `DOWNLOAD_FAILURE_STATUS_DOWNLOADING` -- Already downloading
- `DOWNLOAD_FAILURE_STATUS_NOT_ENOUGH_DISK_SPACE`
- `DOWNLOAD_FAILURE_STATUS_NETWORK_FAILURE`

### 51.4.9 Processing Modes

ODI supports two processing modes:

**Non-streaming (request/response):**

```java
@RequiresPermission(Manifest.permission.USE_ON_DEVICE_INTELLIGENCE)
public void processRequest(@NonNull Feature feature,
        @NonNull @InferenceParams Bundle request,
        @RequestType int requestType,
        @Nullable CancellationSignal cancellationSignal,
        @Nullable ProcessingSignal processingSignal,
        @NonNull @CallbackExecutor Executor callbackExecutor,
        @NonNull ProcessingCallback processingCallback);
```

**Streaming (token-by-token):**

```java
@RequiresPermission(Manifest.permission.USE_ON_DEVICE_INTELLIGENCE)
public void processRequestStreaming(@NonNull Feature feature,
        @NonNull @InferenceParams Bundle request,
        @RequestType int requestType,
        @Nullable CancellationSignal cancellationSignal,
        @Nullable ProcessingSignal processingSignal,
        @NonNull @CallbackExecutor Executor callbackExecutor,
        @NonNull StreamingProcessingCallback streamingProcessingCallback);
```

The streaming mode is essential for LLM inference, where generating a full
response may take seconds but individual tokens arrive much faster.

### 51.4.10 Token Information

The `requestTokenInfo()` API computes token-level metadata without performing
full inference:

```java
@RequiresPermission(Manifest.permission.USE_ON_DEVICE_INTELLIGENCE)
public void requestTokenInfo(@NonNull Feature feature,
        @NonNull @InferenceParams Bundle request,
        @Nullable CancellationSignal cancellationSignal,
        @NonNull @CallbackExecutor Executor callbackExecutor,
        @NonNull OutcomeReceiver<TokenInfo, OnDeviceIntelligenceException> outcomeReceiver);
```

This is useful for:

- Counting tokens before inference (to check context limits)
- Estimating inference cost/time
- Token-level analysis without full generation

### 51.4.11 Lifecycle Listeners

Apps can register to be notified when models are loaded or unloaded:

```java
// OnDeviceIntelligenceManager.java

private final Map<OnDeviceSandboxedInferenceService.LifecycleListener,
        ILifecycleListener.Stub> mLifecycleListeners = new ConcurrentHashMap<>();
```

This allows apps to:

- Show loading indicators when a model is being loaded
- Adapt UI based on model availability
- Pre-warm by triggering model loading before the user needs it

### 51.4.12 Processing State Updates

The system can push processing-state updates into the sandboxed service via
`updateProcessingState(Bundle processingState, IProcessingUpdateStatusCallback callback)`
on the service's binder stub. The stub dispatches to the service's
`onUpdateProcessingState()` override. The
`IProcessingUpdateStatusCallback` reports back whether the service accepted
the update.

State updates allow the system to track:

- Whether the service is actively processing
- How much memory the model is using
- Whether the service is in a degraded state

### 51.4.13 Configuration and DeviceConfig

The system service is controlled through the `ondeviceintelligence`
DeviceConfig namespace:

```java
// OnDeviceIntelligenceManagerService.java

private static final String NAMESPACE_ON_DEVICE_INTELLIGENCE = "ondeviceintelligence";
private static final String KEY_SERVICE_ENABLED = "service_enabled";
private static final boolean DEFAULT_SERVICE_ENABLED = true;
```

OEMs configure the implementation package through system resources. The
service can be temporarily overridden for testing via shell commands.

### 51.4.14 Streaming Inference Protocol Detail

The streaming API delivers partial inference results incrementally, which suits LLM token-by-token output well but is not LLM-specific:

```mermaid
sequenceDiagram
    participant App
    participant Manager as OnDeviceIntelligenceManager
    participant Service as ManagerService
    participant Sandbox as SandboxedInferenceService

    App->>Manager: processRequestStreaming(feature, request, callback)
    Manager->>Service: IPC (IStreamingResponseCallback)
    Service->>Sandbox: processRequestStreaming()

    loop For each generated token
        Sandbox->>Service: onPartialResult(partialResult)
        Service->>Manager: IStreamingResponseCallback.onPartialResult()
        Manager->>App: StreamingProcessingCallback.onPartialResult(bundle)
    end

    Sandbox->>Service: onSuccess(finalResult)
    Service->>Manager: IStreamingResponseCallback.onSuccess()
    Manager->>App: StreamingProcessingCallback.onResult(bundle)
```

The `IStreamingResponseCallback` defines the wire protocol:

```java
// OnDeviceIntelligenceManager.java (processRequestStreaming)

IStreamingResponseCallback callback = new IStreamingResponseCallback.Stub() {
    @Override
    public void onPartialResult(@InferenceParams Bundle result) {
        Binder.withCleanCallingIdentity(() -> {
            callbackExecutor.execute(
                    () -> streamingProcessingCallback.onPartialResult(result));
        });
    }

    @Override
    public void onSuccess(@InferenceParams Bundle result) {
        Binder.withCleanCallingIdentity(() -> {
            callbackExecutor.execute(
                    () -> streamingProcessingCallback.onResult(result));
        });
    }

    @Override
    public void onFailure(int errorCode, String errorMessage,
            PersistableBundle errorParams) {
        Binder.withCleanCallingIdentity(() -> {
            callbackExecutor.execute(
                    () -> streamingProcessingCallback.onError(
                            new OnDeviceIntelligenceException(
                                    errorCode, errorMessage, errorParams)));
        });
    }
```

### 51.4.15 Data Augmentation Protocol

A unique feature of ODI is the data augmentation callback, which allows the
sandboxed inference service to request additional data from the calling app
mid-inference:

```java
// OnDeviceIntelligenceManager.java

@Override
public void onDataAugmentRequest(@NonNull @InferenceParams Bundle request,
        @NonNull RemoteCallback contentCallback) {
    Binder.withCleanCallingIdentity(() -> callbackExecutor.execute(
            () -> processingCallback.onDataAugmentRequest(request, result -> {
                Bundle bundle = new Bundle();
                bundle.putParcelable(AUGMENT_REQUEST_CONTENT_BUNDLE_KEY, result);
                callbackExecutor.execute(() -> contentCallback.sendResult(bundle));
            })));
}
```

```mermaid
sequenceDiagram
    participant App
    participant Sandbox as SandboxedInferenceService

    App->>Sandbox: processRequest(initialData)
    Sandbox->>Sandbox: Begin inference
    Note over Sandbox: Needs additional context
    Sandbox->>App: onDataAugmentRequest(request)
    App->>App: Fetch additional data
    App->>Sandbox: contentCallback.sendResult(augmentedData)
    Sandbox->>Sandbox: Continue inference with augmented data
    Sandbox->>App: onResult(finalResponse)
```

This pattern enables retrieval-augmented generation (RAG) where the model
can request relevant documents mid-generation.

### 51.4.16 ProcessingSignal

Beyond `CancellationSignal`, ODI provides a `ProcessingSignal` for
sending custom control signals to the inference service during processing:

```java
// OnDeviceIntelligenceManager.java

public void processRequest(@NonNull Feature feature,
        @NonNull @InferenceParams Bundle request,
        @RequestType int requestType,
        @Nullable CancellationSignal cancellationSignal,
        @Nullable ProcessingSignal processingSignal,
        @NonNull @CallbackExecutor Executor callbackExecutor,
        @NonNull ProcessingCallback processingCallback) {
```

This allows apps to:

- Adjust generation parameters mid-stream (e.g., change temperature)
- Signal context updates
- Provide real-time feedback to the model

### 51.4.17 Power Attribution

ODI tracks inference power usage for attribution:

```java
// OnDeviceIntelligenceManager.java

@RequiresPermission(Manifest.permission.DUMP)
@FlaggedApi(FLAG_ON_DEVICE_INTELLIGENCE_25Q4)
public @NonNull List<InferenceInfo> getLatestInferenceInfo(
        @CurrentTimeMillisLong long startTimeEpochMillis) {
    return mService.getLatestInferenceInfo(startTimeEpochMillis);
}
```

This allows the system to correctly attribute battery usage to the app that
triggered the inference rather than blaming the inference service itself.

### 51.4.18 Security Boundaries

The ODI framework enforces several security boundaries:

```mermaid
graph TB
    subgraph "App Process"
        A["App<br/>(USE_ON_DEVICE_INTELLIGENCE)"]
    end

    subgraph "system_server"
        B["ManagerService<br/>(permission enforcement)"]
    end

    subgraph "OEM Process"
        C["IntelligenceService<br/>(model management,<br/>storage access)"]
    end

    subgraph "Isolated Process"
        D["SandboxedInferenceService<br/>(NO network, NO storage,<br/>NO content providers)"]
    end

    A -->|"permission gate"| B
    B -->|"bind normal"| C
    B -->|"bind isolated"| D
    C -->|"ParcelFileDescriptor only"| D

    style D fill:#ffe0e0
```

**Key restrictions on the isolated process:**

- No network access (android:isolatedProcess=true)
- No access to app data directory
- No access to content providers
- Can only receive explicitly passed file descriptors
- Memory limits enforced by the system
- Process can be killed by the system at any time

This design means that an attacker cannot exfiltrate data from the device.
This holds even if the attacker compromises the inference engine
(e.g., through a model weight poisoning attack).

### 51.4.19 Typed Content and the Embedding / Image-Description Models (Android 17)

The ODI surface described above is the generic, `Bundle`-based `processRequest` path. Android 17
adds a *typed* layer on top, gated by the `on_device_intelligence_26q2` flag
(`packages/modules/NeuralNetworks/flags/ondevice_intelligence.aconfig:26`), under
`frameworks/base/packages/NeuralNetworks/framework/platform/java/android/app/ondeviceintelligence/`:

- **Structured multimodal content.** `Content.java` and its `Part` carry typed pieces -- text,
  image, and audio -- with large blobs streamed by `ParcelFileDescriptor` rather than copied
  through a `Bundle`. A common `OnDeviceModel` base (with `MODEL_STATUS_*` states) and a
  `ModelDownloadCallback` give models a uniform availability/download lifecycle.
- **Two concrete typed model families.** `embedding/EmbeddingModel.java` produces vector
  embeddings (an `EmbeddingRequest` of `Content` to an `EmbeddingResponse` of
  `EmbeddingVector`s, with `getDimension()` / `getSupportedModalities()`), and
  `imagedescription/ImageDescriptionModel.java` turns an image into a text description. The
  `OnDeviceIntelligenceManager` gains matching `list…Models()` / `generate…()` entry points for
  both, all `@FlaggedApi(FLAG_ON_DEVICE_INTELLIGENCE_26Q2)`.

These extend ODI from "run an opaque generative model over a Bundle" to "call a typed embedding
or image-description model over structured multimodal content." This is the shape agentic
features need for retrieval (embeddings) and visual grounding (image description). It stays inside
the same sandboxed-inference isolation of 51.4.18.

### 51.4.20 Android 17 QPR2: Gateway Sessions, Prewarming, and Content Protection

Android 17 QPR2 extends OnDeviceIntelligence with direct AI Gateway sessions,
model prewarming, embedding lifecycle dates, and content-protection scanning:

- **AI Gateway sessions (`on_device_intelligence_26q4`).** Privileged system
  apps with binding restrictions (such as Private Compute Core apps) can query
  `OnDeviceIntelligenceManager.getAvailableAiGatewayBackends()`
  (`OnDeviceIntelligenceManager.java:1390`) and call `createGatewaySession()`
  (`:1422`). The platform binds an OEM's `OnDeviceIntelligenceGatewayService`
  (`OnDeviceIntelligenceGatewayService.java:57-153`) holding
  `PROVIDE_ON_DEVICE_INTELLIGENCE` and returns a `GatewaySession`
  (`GatewaySession.java:48-96`) carrying the backend's direct `IBinder` and
  metadata `PersistableBundle`. Both APIs are gated by
  `android.app.ondeviceintelligence.flags.on_device_intelligence_26q4`
  (`packages/modules/NeuralNetworks/flags/ondevice_intelligence.aconfig:33-37`).
- **Prewarming and request kinds.** `OnDeviceModel.prewarm()`
  (`OnDeviceModel.java:212-223`) lets callers warm a model before inference.
  `OnDeviceModel` also defines `OPTION_OVERRIDE_REQUEST_KIND` and
  `REQUEST_KIND_INTERACTIVE` (LIFO), `REQUEST_KIND_NON_INTERACTIVE` (FIFO), and
  `REQUEST_KIND_OPPORTUNISTIC` (`OnDeviceModel.java:75-137`) under
  `on_device_intelligence_26q4`.
- **Embedding lifecycle dates and options.** `EmbeddingModel` adds
  `getReleaseDate()` and `getShutdownDate()` (`EmbeddingModel.java:245,279`)
  under `on_device_intelligence_26q4` so callers can schedule vector reindexing
  before a model retires. `EmbeddingRequest` adds `getRequestOptions()`
  (`EmbeddingRequest.java:175`).
- **Content protection scanning.** Under
  `android.app.privatecompute.flags.enable_intent_classification`,
  `OnDeviceIntelligenceManager.fetchContentProtectionModel()` (`:1122`) returns
  a `ContentProtectionModel` (`contentprotection/ContentProtectionModel.java:52`).
  `scanContent()` (`:1190`, `@Hide`) evaluates a `ContentProtectionRequest` and
  returns `ContentProtectionResponse` (`ContentProtectionResponse.java:43-209`).
  The response carries a `FLAG_CATEGORY_*` sensitivity bitmask (`HEALTH`,
  `FINANCE`, `POLITICS`, `RELIGION`, `RACE`, `SEXUAL_ORIENTATION`,
  `BIOMETRICS`, `TRADE_UNIONS`).
- **Async inference info.** `OnDeviceIntelligenceManager.getLatestInferenceInfo()`
  adds an asynchronous `OutcomeReceiver` overload (`:680`).

---

## 51.5 NeuralNetworks (NNAPI)

The Neural Networks API (NNAPI) is AOSP's hardware abstraction for
accelerated ML inference. It has been part of AOSP since Android 8.1 and is
now delivered as a Mainline module.

Android 17 introduces a higher-level NPU access surface under
`frameworks/base/core/java/android/npumanager/` (`packages/modules/NpuManager/`,
covered in Chapter 53). In Android 17 QPR2, `android.hardware.neuralnetworks`
(`IDevice`) is removed from `compatibility_matrix.202704.xml`, and AOSP retires
its bundled vendor NNAPI driver stacks (`external/armnn`,
`external/android-nn-driver`, `external/ComputeLibrary`, and
`external/renderscript-intrinsics-replacement-toolkit`). This section documents
the NNAPI runtime architecture in `packages/modules/NeuralNetworks/`.

**Source tree:**

```
packages/modules/NeuralNetworks/          (104 MB)
    runtime/                              -- C++ runtime library
        NeuralNetworks.cpp                -- C API entry points
        Manager.cpp -- Device management
        CompilationBuilder.cpp            -- Model compilation
        ExecutionBuilder.cpp              -- Inference execution
        ExecutionPlan.cpp                 -- Multi-device partitioning
        ...
    common/types/include/nnapi/
        IDevice.h                         -- HAL device interface
        Types.h                           -- Shared type definitions
    driver/                               -- Reference CPU driver
    framework/                            -- Java/AIDL framework
    service/                              -- NNAPI service
    extensions/                           -- Vendor extensions
    shim_and_sl/                          -- Support library / shim
```

### 51.5.1 Architecture

```mermaid
graph TB
    subgraph "App Process"
        APP["ML Framework<br/>(TFLite, ONNX, etc.)"]
        CAPI["C API<br/>(NeuralNetworks.h)"]
    end

    subgraph "NNAPI Runtime"
        MGR["Manager<br/>(device discovery)"]
        COMP["CompilationBuilder<br/>(model optimization)"]
        EXEC["ExecutionBuilder<br/>(inference dispatch)"]
        PLAN["ExecutionPlan<br/>(multi-device partitioning)"]
        BURST["BurstBuilder<br/>(reusable execution)"]
    end

    subgraph "HAL Layer"
        IDEV["IDevice<br/>(driver interface)"]
        IPM["IPreparedModel<br/>(compiled model)"]
        IBUF["IBuffer<br/>(shared memory)"]
    end

    subgraph "Hardware"
        CPU["CPU<br/>(reference)"]
        GPU["GPU"]
        DSP["DSP"]
        NPU["NPU / TPU"]
    end

    APP --> CAPI
    CAPI --> MGR
    MGR --> COMP
    COMP --> PLAN
    PLAN --> EXEC
    EXEC -.->|"optional burst path"| BURST
    EXEC --> IDEV
    BURST --> IDEV
    IDEV --> IPM
    IDEV --> IBUF
    IDEV --> CPU
    IDEV --> GPU
    IDEV --> DSP
    IDEV --> NPU
```

### 51.5.2 The C API

The public API is a C interface defined in `NeuralNetworks.h`. The
implementation in `NeuralNetworks.cpp` validates parameters and delegates to
C++ builder classes:

```cpp
// packages/modules/NeuralNetworks/runtime/NeuralNetworks.cpp

// Contains all the entry points to the C Neural Networks API.
// We do basic validation of the operands and then call the class
// that implements the functionality.
```

Key data types verified at compile time:

```cpp
static_assert(ANEURALNETWORKS_FLOAT32 == 0, "...");
static_assert(ANEURALNETWORKS_INT32 == 1, "...");
static_assert(ANEURALNETWORKS_UINT32 == 2, "...");
static_assert(ANEURALNETWORKS_TENSOR_FLOAT32 == 3, "...");
static_assert(ANEURALNETWORKS_TENSOR_INT32 == 4, "...");
static_assert(ANEURALNETWORKS_TENSOR_QUANT8_ASYMM == 5, "...");
```

### 51.5.3 The Runtime Pipeline

The NNAPI execution pipeline has four stages:

```mermaid
graph LR
    A["1. Model<br/>Definition"] --> B["2. Compilation"]
    B --> C["3. Execution"]
    C --> D["4. Result<br/>Retrieval"]

    A2["ANeuralNetworksModel_create()"] --> A
    B2["ANeuralNetworksCompilation_create()"] --> B
    C2["ANeuralNetworksExecution_create()"] --> C
    D2["ANeuralNetworksExecution_getOutput*()"] --> D
```

1. **Model Definition** -- Build a computation graph with operands and
   operations. Each operation maps to a standardized neural network operator
   (convolution, pooling, activation, etc.).

2. **Compilation** -- The `CompilationBuilder` selects devices, partitions the
   model across multiple accelerators if beneficial, and generates
   device-specific code.

3. **Execution** -- The `ExecutionBuilder` dispatches work to devices. Can be
   synchronous, asynchronous, or fenced.

4. **Result Retrieval** -- Output tensors are read from shared memory buffers.

### 51.5.4 The HAL: IDevice

The `IDevice` interface represents a hardware accelerator driver:

```cpp
// packages/modules/NeuralNetworks/common/types/include/nnapi/IDevice.h

class IDevice {
   public:
    virtual const std::string& getName() const = 0;
    virtual const std::string& getVersionString() const = 0;
    virtual Version getFeatureLevel() const = 0;
    virtual DeviceType getType() const = 0;
    // Model compilation
    virtual GeneralResult<SharedPreparedModel> prepareModel(...) const = 0;
    // Memory allocation
    virtual GeneralResult<SharedBuffer> allocate(...) const = 0;
    ...
```

Device types include:

| Type | Description |
|------|-------------|
| `DeviceType::CPU` | Reference CPU implementation |
| `DeviceType::GPU` | Graphics processing unit |
| `DeviceType::ACCELERATOR` | Dedicated ML accelerator (NPU/TPU) |
| `DeviceType::OTHER` | Other hardware |

### 51.5.5 Multi-Device Partitioning

The `ExecutionPlan` handles model partitioning across multiple devices.
If a model contains operations that different accelerators handle best,
NNAPI can split the model:

```mermaid
graph TB
    subgraph "Model Graph"
        OP1[Conv2D] --> OP2[ReLU]
        OP2 --> OP3[MaxPool]
        OP3 --> OP4[FullyConnected]
        OP4 --> OP5[Softmax]
    end

    subgraph "Partitioned"
        P1["Partition 1: GPU<br/>Conv2D + ReLU + MaxPool"]
        P2["Partition 2: NPU<br/>FullyConnected + Softmax"]
    end

    OP3 --> P1
    OP5 --> P2
    P1 -- "shared memory" --> P2
```

### 51.5.6 Burst Execution

The `BurstBuilder` creates a reusable execution context for repeated
inferences with different input data but the same model. This amortizes
compilation and setup costs:

```cpp
// packages/modules/NeuralNetworks/runtime/Manager.h

class RuntimeExecution {
   public:
    virtual std::tuple<int, std::vector<OutputShape>, Timing> compute(
            const SharedBurst& burstController,
            const OptionalTimePoint& deadline) const = 0;

    virtual std::tuple<int, int, ExecuteFencedInfoCallback, Timing> computeFenced(
            const std::vector<int>& waitFor,
            const OptionalTimePoint& deadline,
            const OptionalDuration& timeoutDurationAfterFence) const = 0;
};
```

### 51.5.7 Vendor Extensions

The `extensions/` directory allows vendors to define custom operations and
data types beyond the standard NNAPI specification. Extensions use a
namespaced identifier to avoid conflicts:

```
vendor.google.custom_op = 0x0001
```

### 51.5.8 Support Library and Shim

The `shim_and_sl/` directory provides:

- **Support Library (SL):** A standalone library that apps can bundle for
  consistent NNAPI behavior across Android versions.

- **Shim:** Bridges between AIDL and HIDL HAL versions for backward
  compatibility.

### 51.5.9 The RuntimePreparedModel Abstraction

The `RuntimePreparedModel` provides a unified interface for both hardware
accelerated and CPU-based execution:

```cpp
// packages/modules/NeuralNetworks/runtime/Manager.h

class RuntimePreparedModel {
   public:
    virtual const Device* getDevice() const = 0;
    virtual SharedPreparedModel getInterface() const = 0;

    virtual std::tuple<int, std::vector<OutputShape>, Timing> execute(
            const std::vector<ModelArgumentInfo>& inputs,
            const std::vector<ModelArgumentInfo>& outputs,
            const std::vector<const RuntimeMemory*>& memories,
            const SharedBurst& burstController,
            MeasureTiming measure,
            const OptionalTimePoint& deadline,
            const OptionalDuration& loopTimeoutDuration,
            const std::vector<TokenValuePair>& metaData) const = 0;

    virtual std::tuple<int, int, ExecuteFencedInfoCallback, Timing> executeFenced(
            const std::vector<ModelArgumentInfo>& inputs,
            const std::vector<ModelArgumentInfo>& outputs,
            const std::vector<const RuntimeMemory*>& memories,
            const std::vector<int>& waitFor,
            MeasureTiming measure,
            const OptionalTimePoint& deadline,
            const OptionalDuration& loopTimeoutDuration,
            const OptionalDuration& timeoutDurationAfterFence,
            const std::vector<TokenValuePair>& metaData) const = 0;
```

The `executeFenced` variant supports:

- **Wait-for fences**: Synchronize with other GPU/DSP work
- **Timeout after fence**: Set a deadline relative to fence signaling
- **Timing measurement**: Optionally collect execution timing

### 51.5.10 NNAPI Data Types

The C API defines a rich set of tensor and scalar types:

```cpp
// packages/modules/NeuralNetworks/runtime/NeuralNetworks.cpp

static_assert(ANEURALNETWORKS_FLOAT32 == 0);
static_assert(ANEURALNETWORKS_INT32 == 1);
static_assert(ANEURALNETWORKS_UINT32 == 2);
static_assert(ANEURALNETWORKS_TENSOR_FLOAT32 == 3);
static_assert(ANEURALNETWORKS_TENSOR_INT32 == 4);
static_assert(ANEURALNETWORKS_TENSOR_QUANT8_ASYMM == 5);
static_assert(ANEURALNETWORKS_BOOL == 6);
static_assert(ANEURALNETWORKS_TENSOR_QUANT16_SYMM == 7);
static_assert(ANEURALNETWORKS_TENSOR_FLOAT16 == 8);
static_assert(ANEURALNETWORKS_TENSOR_BOOL8 == 9);
static_assert(ANEURALNETWORKS_FLOAT16 == 10);
static_assert(ANEURALNETWORKS_TENSOR_QUANT8_SYMM_PER_CHANNEL == 11);
static_assert(ANEURALNETWORKS_TENSOR_QUANT16_ASYMM == 12);
static_assert(ANEURALNETWORKS_TENSOR_QUANT8_SYMM == 13);
```

The `static_assert` checks guarantee ABI stability -- if any constant changes,
compilation fails.

### 51.5.11 Device Discovery

The `Manager` class discovers available accelerators at runtime:

```mermaid
graph TB
    MGR["Manager::getDevices()"]
    MGR --> REG["Device Registry"]
    REG --> HAL_DEV1["HAL Device 1<br/>(GPU via AIDL)"]
    REG --> HAL_DEV2["HAL Device 2<br/>(NPU via AIDL)"]
    REG --> HAL_DEV3["HAL Device 3<br/>(DSP via HIDL shim)"]
    REG --> CPU_DEV["CPU Reference<br/>(built-in)"]
```

The Manager:

1. Queries the `IDevice` service manager for registered accelerators
2. Reads their capabilities (supported operations, performance info)
3. Maintains a device list for model compilation and execution
4. Falls back to the CPU reference implementation if no accelerators match

### 51.5.12 Memory Management

NNAPI uses shared memory for zero-copy data transfer between the app and
accelerators:

```mermaid
graph LR
    APP["App Memory<br/>(AHardwareBuffer)"] --> SHARED["Shared Memory<br/>(ashmem / ion)"]
    SHARED --> ACCEL["Accelerator<br/>DMA"]
```

The `RuntimeMemory` class manages memory pools:

- **AHardwareBuffer**: For GPU-accessible memory
- **Ashmem**: For CPU-to-accelerator sharing
- **Ion/DMA-buf**: For direct hardware DMA access

### 51.5.13 NNAPI Feature Levels

NNAPI has evolved through several feature levels, each adding new operations
and capabilities:

| Feature Level | Android Version | Key Additions |
|---------------|-----------------|---------------|
| 1 | 8.1 (API 27) | Basic ops: Conv2D, MaxPool, ReLU |
| 2 | 9 (API 28) | More ops: DIV, SUB, PAD, TRANSPOSE, STRIDED_SLICE |
| 3 | 10 (API 29) | Many new ops, per-channel quantization, introspection |
| 4 | 11 (API 30) | Control flow (IF, WHILE), fenced execution, signed 8-bit quantization (`TENSOR_QUANT8_ASYMM_SIGNED`), quality of service, model priority |
| 5 | 12 (API 31) | Reusable executions (`ANeuralNetworksExecution_setReusable`), memory-domain improvements |
| 6 | — | AIDL HAL interface |
| 7 | — | Vendor extensions |
| 8 | — | Flatbuffer model format |

Feature levels above 5 deliberately have no Android API-level mapping. The
enum values are `ANEURALNETWORKS_FEATURE_LEVEL_6 = 1000006`, `..._7 =
1000007`, and `..._8 = 1000008`. The reason is that the NNAPI specification
can be updated between Android API releases. Code must compare the outputs of
`ANeuralNetworksDevice_getFeatureLevel` /
`ANeuralNetworks_getRuntimeFeatureLevel` against the `FeatureLevelCode`
constants, never against `Build.VERSION.SDK_INT`.

### 51.5.14 Telemetry

The runtime includes a `Telemetry` module that collects anonymized performance
metrics:

```cpp
// packages/modules/NeuralNetworks/runtime/NeuralNetworks.cpp

#include "Telemetry.h"
```

Metrics include:

- Compilation time per device
- Execution latency
- Error rates
- Device selection outcomes
- Memory allocation patterns

### 51.5.15 The NNAPI C API Lifecycle

A complete NNAPI workflow involves these API calls in order:

```mermaid
graph TD
    A["ANeuralNetworksModel_create()"] --> B["ANeuralNetworksModel_addOperand()<br/>(repeat for each tensor)"]
    B --> C["ANeuralNetworksModel_setOperandValue()<br/>(for constants)"]
    C --> D["ANeuralNetworksModel_addOperation()<br/>(repeat for each op)"]
    D --> E["ANeuralNetworksModel_identifyInputsAndOutputs()"]
    E --> F["ANeuralNetworksModel_finish()"]
    F --> G["ANeuralNetworksCompilation_create()"]
    G --> H["ANeuralNetworksCompilation_setPreference()"]
    H --> I["ANeuralNetworksCompilation_finish()"]
    I --> J["ANeuralNetworksExecution_create()"]
    J --> K["ANeuralNetworksExecution_setInput()<br/>(bind input buffers)"]
    K --> L["ANeuralNetworksExecution_setOutput()<br/>(bind output buffers)"]
    L --> M["ANeuralNetworksExecution_compute()<br/>or startCompute()"]
    M --> N["Read output buffers"]
    N --> O["ANeuralNetworksExecution_free()"]
    O --> P["ANeuralNetworksCompilation_free()"]
    P --> Q["ANeuralNetworksModel_free()"]
```

### 51.5.16 Compilation Preferences

```c
// ANeuralNetworksCompilation_setPreference() options:
ANEURALNETWORKS_PREFER_LOW_POWER       // Battery efficient
ANEURALNETWORKS_PREFER_FAST_SINGLE_ANSWER  // Minimum latency
ANEURALNETWORKS_PREFER_SUSTAINED_SPEED    // Sustained throughput
```

These preferences guide device selection:

- `LOW_POWER` may prefer a DSP over a GPU
- `FAST_SINGLE_ANSWER` may prefer GPU with highest peak performance
- `SUSTAINED_SPEED` may prefer a device with thermal headroom

### 51.5.17 Error Handling

NNAPI uses integer error codes for all operations:

| Code | Name | Meaning |
|------|------|---------|
| 0 | `ANEURALNETWORKS_NO_ERROR` | Success |
| 1 | `ANEURALNETWORKS_OUT_OF_MEMORY` | Memory allocation failed |
| 2 | `ANEURALNETWORKS_INCOMPLETE` | Operation not yet completed |
| 3 | `ANEURALNETWORKS_UNEXPECTED_NULL` | Null pointer where non-null expected |
| 4 | `ANEURALNETWORKS_BAD_DATA` | Invalid model or data |
| 5 | `ANEURALNETWORKS_OP_FAILED` | Hardware execution failure |
| 6 | `ANEURALNETWORKS_BAD_STATE` | Invalid state for this operation |
| 7 | `ANEURALNETWORKS_UNMAPPABLE` | Cannot map to this device |
| 8 | `ANEURALNETWORKS_OUTPUT_INSUFFICIENT_SIZE` | Output buffer too small |
| 9 | `ANEURALNETWORKS_UNAVAILABLE_DEVICE` | Device unavailable |
| 10 | `ANEURALNETWORKS_MISSED_DEADLINE_TRANSIENT` | Temporary deadline miss |
| 11 | `ANEURALNETWORKS_MISSED_DEADLINE_PERSISTENT` | Persistent deadline miss |
| 12 | `ANEURALNETWORKS_RESOURCE_EXHAUSTED_TRANSIENT` | Temporary resource exhaustion |
| 13 | `ANEURALNETWORKS_RESOURCE_EXHAUSTED_PERSISTENT` | Persistent resource exhaustion |
| 14 | `ANEURALNETWORKS_DEAD_OBJECT` | Driver process died |

### 51.5.18 Supported Operations

NNAPI supports over 100 neural network operations including:

**Activation functions:**

- RELU, RELU1, RELU6
- LOGISTIC (sigmoid)
- TANH
- ELU, HARD_SWISH

**Convolution:**

- CONV_2D, DEPTHWISE_CONV_2D
- TRANSPOSE_CONV_2D
- GROUPED_CONV_2D

**Pooling:**

- AVERAGE_POOL_2D, MAX_POOL_2D
- L2_POOL_2D

**Normalization:**

- L2_NORMALIZATION
- LOCAL_RESPONSE_NORMALIZATION
- INSTANCE_NORMALIZATION

**Recurrent:**

- LSTM, UNIDIRECTIONAL_SEQUENCE_LSTM
- BIDIRECTIONAL_SEQUENCE_LSTM
- UNIDIRECTIONAL_SEQUENCE_RNN
- BIDIRECTIONAL_SEQUENCE_RNN

**Element-wise:**

- ADD, SUB, MUL, DIV
- FLOOR, ABS, NEG
- POW, SQRT, RSQRT, EXP, LOG
- SIN, MINIMUM, MAXIMUM
- LESS, LESS_EQUAL, EQUAL, NOT_EQUAL

**Shape manipulation:**

- RESHAPE, SQUEEZE, EXPAND_DIMS
- CONCATENATION, SPLIT
- TRANSPOSE, GATHER, SELECT
- SLICE, STRIDED_SLICE, PAD
- TILE, REVERSE, BATCH_TO_SPACE_ND

**Control flow:**

- IF, WHILE (added in NNAPI feature level 4, Android 11 / API 30)

### 51.5.19 Module Delivery and Updates

NNAPI is delivered as part of the NeuralNetworks Mainline module
(`com.android.neuralnetworks`), which allows:

- Security patches without full OS update
- New operation support for existing devices
- Bug fixes independent of OEM update cycles
- Consistent behavior across devices

The module is built from:
```
packages/modules/NeuralNetworks/apex/
```

### 51.5.20 Android 17 QPR2: HAL Removal, Vendor Stack Retirement, and LiteRT Shift

Android 17 QPR2 marks the transition away from the NNAPI HAL and AOSP-bundled
vendor stacks:

- **Compatibility matrix removal.** `android.hardware.neuralnetworks` (`IDevice`)
  is absent from `hardware/interfaces/compatibility_matrices/compatibility_matrix.202704.xml`
  (last listed in `compatibility_matrix.202604.xml:384`).
- **Removed vendor and RenderScript projects.** `external/armnn`,
  `external/android-nn-driver`, `external/ComputeLibrary`, and
  `external/renderscript-intrinsics-replacement-toolkit` are removed from the
  Android 17 QPR2 manifest.
- **LiteRT externalization and TensorFlow/TSL 2.19.** `external/tensorflow`
  removes `tensorflow/lite/experimental/litert` (moved upstream to
  `google-ai-edge/litert`). Meanwhile,
  `packages/modules/NeuralNetworks/Android.bp:49-51` adds
  `ml_dtypes_headers`, and `packages/modules/NeuralNetworks/common/Android.bp`
  links `tensorflow_headers` for TensorFlow/TSL 2.19. Updated CPU operations
  include `cpu_operations/Reverse.cpp:70-75`,
  `cpu_operations/Multinomial.cpp:29-35`, and
  `common/random/random_distributions.h:31-37`. On-device ML execution shifts
  to `NpuManager` (Chapter 53), `OnDeviceIntelligence` (51.4), and standalone
  LiteRT SDKs.

---

## 51.6 OnDevicePersonalization and Federated Learning

The OnDevicePersonalization (ODP) Mainline module provides infrastructure for
privacy-preserving machine learning that keeps raw data on-device while
producing useful aggregate models.

> **Android 17 status: deprecation.** The ODP public API surface is now marked
> `@Deprecated` behind the new `odp_depreciation_enabled` flag
> (`packages/modules/OnDevicePersonalization/flags/ondevicepersonalization_flags.aconfig:78`). The module and
> the architecture below still ship, but new code should not target the ODP APIs.
> The platform invests in the agentic/on-device-inference direction. This direction is the
> OnDeviceIntelligence + ContentSafety family (51.4, 51.15). The section below documents the
> mechanism as it stands, with that deprecation in mind.

**Source tree:**

```
packages/modules/OnDevicePersonalization/     (~890 files, ~580 excluding tests)
    framework/                                -- Public API
    federatedcompute/                         -- Federated learning engine
        src/com/android/federatedcompute/services/
            training/
                IsolatedTrainingService.java  -- Isolated TFLite runtime
                IsolatedTrainingServiceImpl.java
            examplestore/                     -- Training data management
            scheduling/                       -- Job scheduling
            common/                           -- Shared utilities
    systemservice/                            -- System service
    pluginlib/                                -- Plugin interface for OEMs
    samples/                                  -- Sample implementations
```

### 51.6.1 Architecture

```mermaid
graph TB
    subgraph "App Process"
        APP_DATA[App Data]
        ODP_CLIENT[ODP Client API]
    end

    subgraph "ODP Module Process"
        ODP_SVC["OnDevicePersonalization<br/>Service"]
        FC_SCHED["Federated Compute<br/>Scheduler"]
        EXAMPLE_STORE[Example Store]
    end

    subgraph "Isolated Process"
        ITS[IsolatedTrainingService]
        TFLITE[TFLite Runtime]
    end

    subgraph "Remote Server"
        FC_SERVER["Federated Compute<br/>Server"]
    end

    APP_DATA --> ODP_CLIENT
    ODP_CLIENT --> ODP_SVC
    ODP_SVC --> FC_SCHED
    FC_SCHED --> EXAMPLE_STORE
    EXAMPLE_STORE --> ITS
    ITS --> TFLITE
    FC_SCHED -- "aggregated updates<br/>(differential privacy)" --> FC_SERVER
    FC_SERVER -- "global model<br/>updates" --> FC_SCHED
```

### 51.6.2 Federated Learning Concepts

Federated learning trains a shared model across many devices without
centralizing the training data:

```mermaid
sequenceDiagram
    participant Server as Federated Compute Server
    participant Device1 as Device A
    participant Device2 as Device B
    participant Device3 as Device C

    Server->>Device1: Send global model v1
    Server->>Device2: Send global model v1
    Server->>Device3: Send global model v1

    Device1->>Device1: Train on local data
    Device2->>Device2: Train on local data
    Device3->>Device3: Train on local data

    Device1->>Server: Send gradient update (+ noise)
    Device2->>Server: Send gradient update (+ noise)
    Device3->>Server: Send gradient update (+ noise)

    Server->>Server: Aggregate updates, Apply differential privacy
    Server->>Device1: Send global model v2
```

### 51.6.3 IsolatedTrainingService

The actual TFLite training runs in an isolated process:

```java
// packages/modules/OnDevicePersonalization/federatedcompute/
//   src/.../training/IsolatedTrainingService.java

public class IsolatedTrainingService extends Service {
    private IIsolatedTrainingService.Stub mBinder;

    @Override
    public void onCreate() {
        mBinder = new IsolatedTrainingServiceImpl(this);
    }

    @Override
    public IBinder onBind(Intent intent) {
        return mBinder;
    }
}
```

The `IsolatedTrainingServiceImpl` loads the TFLite runtime and executes
training rounds. Training data is provided through an `ExampleStore`
abstraction that iterates over the device's local examples without exposing
raw data to the network-connected scheduling process.

### 51.6.4 Example Store

The example store provides training data to the isolated process:

```
federatedcompute/src/.../examplestore/
    ExampleIterator.java              -- Iterator interface
    FederatedExampleIterator.java     -- Federated compute iterator
    ExampleConsumptionRecorder.java   -- Tracks data usage
    ExampleStoreServiceProvider.java  -- Service binding
```

### 51.6.5 Scheduling and Conditions

Federated compute jobs are scheduled through Android's `JobScheduler`
with conditions that protect user experience:

```
federatedcompute/src/.../scheduling/
    FederatedComputeJobManager.java
```

Training runs only when the device is:

- Charging (or above a battery threshold)
- Connected to unmetered network (Wi-Fi)
- Idle

These conditions are tracked by `BatteryInfo` and `NetworkStats` in the
`common/` package.

### 51.6.6 Privacy Protections

The federated compute protocol applies multiple privacy layers:

1. **Isolated process**: Training data never leaves the isolated process
2. **Secure aggregation**: Individual updates are encrypted before sending
3. **Differential privacy**: Noise is added to gradient updates
4. **Minimum cohort size**: Updates are only accepted from groups above
   a threshold, preventing single-device fingerprinting

### 51.6.7 Federated Compute Module Structure

```
packages/modules/OnDevicePersonalization/federatedcompute/
    src/com/android/federatedcompute/services/
        training/
            IsolatedTrainingService.java          -- Isolated service entry
            IsolatedTrainingServiceImpl.java      -- Training logic
        examplestore/
            ExampleIterator.java                  -- Training data iterator
            FederatedExampleIterator.java         -- Federated-specific iterator
            ExampleConsumptionRecorder.java       -- Usage tracking
            ExampleStoreServiceProvider.java      -- Service binding
        scheduling/
            FederatedComputeJobManager.java       -- Job scheduling
        common/
            Flags.java                            -- Feature flags
            PhFlags.java                          -- Phenotype/DeviceConfig-backed flags
            Constants.java                        -- Shared constants
            FederatedComputeExecutors.java        -- Thread pools
            BatteryInfo.java                      -- Battery state
            NetworkStats.java                     -- Network conditions
            TrainingEventLogger.java              -- Metrics
            TrainingResult.java                   -- Training outcome
```

### 51.6.8 Training Protocol

The federated training protocol follows these steps on each device:

```mermaid
graph TB
    A["Scheduler triggers<br/>training job"] --> B{Check conditions}
    B -->|Charging + WiFi + Idle| C["Download global model<br/>from server"]
    B -->|Conditions not met| Z[Skip this round]
    C --> D["Load model in<br/>IsolatedTrainingService"]
    D --> E["Iterate over<br/>local examples"]
    E --> F["Compute local<br/>gradient update"]
    F --> G["Clip gradient<br/>to bounded norm"]
    G --> H["Add calibrated<br/>noise"]
    H --> I["Encrypt with<br/>secure aggregation key"]
    I --> J["Upload encrypted<br/>update to server"]
    J --> K["Server aggregates<br/>once cohort is complete"]
    K --> L["New global model<br/>available"]
```

### 51.6.9 Example Store Architecture

The example store provides a clean abstraction for training data:

```mermaid
graph TB
    subgraph "App Process"
        APP_DATA[App-Specific Data]
    end

    subgraph "ODP Module"
        ESP[ExampleStoreServiceProvider]
        EI[ExampleIterator]
    end

    subgraph "Isolated Training Process"
        FEI[FederatedExampleIterator]
        TF[TFLite Training]
    end

    APP_DATA --> ESP
    ESP --> EI
    EI --> FEI
    FEI --> TF
```

The `ExampleConsumptionRecorder` tracks which training examples have been
used, preventing over-representation of frequently available data.

### 51.6.10 Plugin Architecture

OEMs can extend ODP through the plugin library:

```
packages/modules/OnDevicePersonalization/pluginlib/
```

Plugins allow OEMs to:

- Provide custom example stores
- Implement device-specific training optimizations
- Add custom metrics collection
- Define custom scheduling policies

---

## 51.7 Content Capture and Intelligence

Three framework services work together to capture UI state, classify text
entities, and predict app usage. These services form the "passive
intelligence" layer that powers features like Smart Linkify, Smart Copy,
and app usage predictions.

### 51.7.1 ContentCaptureManager

The Content Capture subsystem silently captures the structure and content of
activities as the user interacts with them:

```java
// frameworks/base/core/java/android/view/contentcapture/ContentCaptureManager.java

@SystemService(Context.CONTENT_CAPTURE_MANAGER_SERVICE)
public final class ContentCaptureManager {
```

**Source:**
`frameworks/base/core/java/android/view/contentcapture/ContentCaptureManager.java`


From the Javadoc:

> Content capture provides real-time, continuous capture of application
> activity, display and events to an intelligence service that is provided by
> the Android system. The intelligence service then uses that info to mediate
> and speed user journey through different apps.

**Design principles:**

| Concern | Mechanism |
|---------|-----------|
| **Privacy** | Intelligence service is a trusted system component; cannot be changed by user; data used only for on-device ML; enforced by process isolation and CDD |
| **Performance** | Only enabled for allowlisted apps/activities; events are buffered and sent in batches |

### 51.7.2 ContentCaptureService

The service side receives captured content:

```
frameworks/base/core/java/android/service/contentcapture/
    ContentCaptureService.java           -- Abstract service base
    ContentCaptureServiceInfo.java       -- Service metadata
    IContentCaptureService.aidl          -- Binder interface
    ActivityEvent.java                   -- Activity lifecycle events
    FlushMetrics.java                    -- Batching metrics
    DataShareCallback.java               -- Data export
```

```mermaid
sequenceDiagram
    participant Activity
    participant CCSession as ContentCaptureSession
    participant CCM as ContentCaptureManager
    participant CCMS as ContentCaptureManagerService
    participant CCS as ContentCaptureService (OEM implementation)

    Activity->>CCSession: onStart/onResume
    CCSession->>CCSession: Capture view structure
    CCSession->>CCM: Buffer events
    CCM->>CCMS: Flush batch
    CCMS->>CCS: onContentCaptureEvents(sessionId, events)
    CCS->>CCS: ML analysis (entity detection, context building)
```

### 51.7.3 TextClassifierService

The `TextClassifierService` provides entity classification for text:

```
frameworks/base/core/java/android/service/textclassifier/
    TextClassifierService.java
```

Capabilities:

| API | Function |
|-----|----------|
| `onSuggestSelection()` | Expand a text selection to cover a complete entity |
| `onClassifyText()` | Classify selected text (phone, email, address, etc.) |
| `onGenerateLinks()` | Generate clickable links for entities in text |
| `onDetectLanguage()` | Detect the language of a text span |
| `onSuggestConversationActions()` | Suggest actions for conversation messages |

```mermaid
graph LR
    A[User selects text] --> B[TextClassifierManager]
    B --> C[TextClassifierService]
    C --> D{Entity Type}
    D -->|Phone| E[Dial action]
    D -->|Address| F[Map action]
    D -->|Email| G[Compose action]
    D -->|URL| H[Browse action]
    D -->|DateTime| I[Calendar action]
```

### 51.7.4 AppPredictionManager

The App Prediction service predicts which apps the user will use next:

```java
// frameworks/base/core/java/android/app/prediction/AppPredictionManager.java

@SystemApi
public final class AppPredictionManager {
    public AppPredictor createAppPredictionSession(
            @NonNull AppPredictionContext predictionContext) {
        return new AppPredictor(mContext, predictionContext);
    }
}
```

The `AppPredictor` provides ranked lists of apps based on context (time of
day, location, recent usage patterns). Launchers use this to order the app
drawer and populate suggestions.

### 51.7.5 TextClassifierService Manifest and Interface

```java
// frameworks/base/core/java/android/service/textclassifier/TextClassifierService.java

@SystemApi
public abstract class TextClassifierService extends Service {
    public static final String SERVICE_INTERFACE =
            "android.service.textclassifier.TextClassifierService";
```

Manifest registration:

```xml
<service android:name=".YourTextClassifierService"
         android:permission="android.permission.BIND_TEXTCLASSIFIER_SERVICE">
    <intent-filter>
        <action android:name="android.service.textclassifier.TextClassifierService" />
    </intent-filter>
</service>
```

The system's default implementation is configured via
`config_defaultTextClassifierPackage`. When no system text classifier is
available, the local fallback is a no-op (`TextClassifier.NO_OP`) —
`TextClassificationManager.getLocalTextClassifier()` logs *"Local
text-classifier not supported"* and returns it. The real
`TextClassifierImpl` ships in `external/libtextclassifier` and runs inside
the default `TextClassifierService` (ExtServices), not in the calling app's
process.

### 51.7.6 Text Classification Flow

```mermaid
sequenceDiagram
    participant App
    participant TCManager as TextClassificationManager
    participant TCMS as TextClassificationManagerService
    participant TCSvc as TextClassifierService

    App->>TCManager: classifyText(text, options)
    TCManager->>TCMS: Binder IPC
    TCMS->>TCSvc: onClassifyText(sessionId, request, callback)
    TCSvc->>TCSvc: Run ML model (entity recognition)
    TCSvc-->>TCMS: TextClassification result
    TCMS-->>TCManager: TextClassification result
    TCManager-->>App: TextClassification (entities, actions, confidence)
```

The `TextClassification` result includes:

- Entity type (phone, email, address, URL, datetime, flight number)
- Confidence score
- Suggested `RemoteAction` objects for each entity
- Language detection results

### 51.7.7 Content Capture Event Batching

The Content Capture system optimizes for performance through event batching:

```mermaid
graph LR
    A["View Change<br/>Event"] --> B["Buffer<br/>(per session)"]
    C["View Change<br/>Event"] --> B
    D["View Change<br/>Event"] --> B
    B -->|"Buffer full<br/>or timeout"| E["Flush"]
    E --> F["ContentCaptureManagerService"]
    F --> G["ContentCaptureService"]
```

Events are buffered per `ContentCaptureSession` and flushed:

- When the buffer reaches capacity
- When a timeout expires
- When the session ends
- When the activity pauses or stops

`FlushMetrics` provides statistics about the batching:

```
frameworks/base/core/java/android/service/contentcapture/FlushMetrics.java
```

### 51.7.8 Content Capture and Data Sharing

The `DataShareCallback` and `DataShareReadAdapter` support sharing captured
content with external analytics while preserving privacy:

```
frameworks/base/core/java/android/service/contentcapture/
    DataShareCallback.java
    DataShareReadAdapter.java
    IDataShareCallback.aidl
    IDataShareReadAdapter.aidl
```

Data sharing uses file descriptors and pipe-based transfer to avoid copying
sensitive content through shared memory.

### 51.7.9 Content Protection

A separate `IContentProtectionService` interface supports content protection
use cases (detecting and redacting sensitive content):

```
frameworks/base/core/java/android/service/contentcapture/
    IContentProtectionService.aidl
    IContentProtectionAllowlistCallback.aidl
```

### 51.7.10 The Intelligence Pipeline

These three services form a coherent pipeline:

```mermaid
graph TB
    subgraph "Capture Layer"
        CC[ContentCaptureService]
    end

    subgraph "Understanding Layer"
        TC[TextClassifierService]
        NER[Named Entity Recognition]
    end

    subgraph "Prediction Layer"
        AP[AppPredictionService]
        RANKING[Usage Ranking Model]
    end

    subgraph "Consumer Layer"
        LAUNCHER[Launcher]
        AUTOFILL[Autofill]
        SHARE[Share Sheet]
        SMARTLINK[Smart Linkify]
    end

    CC --> TC
    CC --> AP
    TC --> NER
    AP --> RANKING
    NER --> SMARTLINK
    NER --> AUTOFILL
    RANKING --> LAUNCHER
    RANKING --> SHARE
```

### 51.7.11 AppPrediction Context

The `AppPredictionContext` configures what kind of predictions are requested:

```java
// frameworks/base/core/java/android/app/prediction/AppPredictionManager.java

@SystemApi
public final class AppPredictionManager {
    @NonNull
    public AppPredictor createAppPredictionSession(
            @NonNull AppPredictionContext predictionContext) {
        return new AppPredictor(mContext, predictionContext);
    }
}
```

The prediction context specifies:

- **UI surface**: Where predictions will be displayed (launcher, share sheet)
- **Prediction count**: How many predictions to return
- **Package name**: The app requesting predictions
- **Extras**: Additional context-specific parameters

### 51.7.12 Privacy Architecture for Intelligence Services

All three services share a common privacy model:

```mermaid
graph TB
    subgraph "Privacy Guarantees"
        A["Trusted System Component<br/>(cannot be changed by user)"]
        B["Process Isolation<br/>(separate process)"]
        C["CDD Requirements<br/>(OEM attestation)"]
        D["On-Device Only<br/>(no cloud upload)"]
        E["User Control<br/>(global disable via Settings)"]
    end

    A --> F["Intelligence Service"]
    B --> F
    C --> F
    D --> F
    E --> F
```

The CDD (Compatibility Definition Document) requires that:

- The intelligence service cannot transmit captured data off-device
- The service must respect user's privacy settings
- The service must be declared by the device manufacturer
- Third-party apps cannot replace the intelligence service

### 51.7.13 Android 17 QPR2: ContentCaptureProcessingService and Single-Buffer Shared Memory

Android 17 QPR2 adds an in-`system_server` processing pipeline when no OEM
`ContentCaptureService` package is overlaid:

- **`SystemServer` and flag gating.** In
  `frameworks/base/services/java/com/android/server/SystemServer.java:3814-3820`,
  `startContentCaptureService()` checks `Flags.enableContentCaptureProcessingService()`
  (`trunk_staging` enabled) alongside `DeviceConfig` property
  `DEVICE_CONFIG_PROPERTY_ENABLE_CONTENT_CAPTURE_PROCESSING` and
  `R.bool.config_enableContentCaptureProcessing`. When both are enabled, Content
  Capture starts even without `config_defaultContentCaptureService`.
- **`ContentCaptureProcessingService` in `system_server`.**
  `frameworks/base/services/contentcapture/java/com/android/server/contentcapture/processing/ContentCaptureProcessingService.java:66,138,254-333`
  is instantiated per user by `ContentCapturePerUserService` when no remote
  service component resolves. It registers `EphemeralMemoryModule` and
  `ConversationProcessingModule`, tracks `ContentCaptureProcessingSession`
  instances (`:330-333`), exposes `IContentCaptureDirectManager`, and routes
  `TargetedHint` outputs to `PersonalContextManagerInternal.publishTriggeringHint()`
  (`:254-302`).
- **`ContentCaptureProcessingConfigurationProviderService`.**
  `frameworks/base/core/java/android/service/contentcapture/ContentCaptureProcessingConfigurationProviderService.java:52-54`
  defines the `@SystemApi` `@FlaggedApi` service (bound with
  `BIND_CONTENT_CAPTURE_PROCESSING_CONFIGURATION_PROVIDER` from packages listed in
  `config_contentCaptureProcessingConfigurationProviders`) that supplies
  allowlists and `ContentCaptureProcessingRule` sets to
  `ContentCaptureConfigurationFetcher`.
- **`ContentCaptureSingleBufferMemoryManager`.**
  `frameworks/base/core/java/android/view/contentcapture/ContentCaptureSingleBufferMemoryManager.java:32`
  implements a Single Free List First-Fit allocator with an *O(1)* node cache
  (`mNodeFreeList`) inside a contiguous `ByteBuffer`. Four-byte boundary tags
  isolate producer heap allocations from stateless consumer scans.

---

## 51.8 AppSearch

AppSearch is AOSP's on-device full-text search engine, delivered as a Mainline
module. It underpins the AppFunctions discovery mechanism and provides
structured data indexing for any app.

**Source tree:**

```
packages/modules/AppSearch/
    framework/java/android/app/appsearch/
        AppSearchManager.java                -- System service entry point
        AppSearchSession.java                -- Per-database session
    framework/java/external/android/app/appsearch/
        GenericDocument.java                 -- Base document type
        SearchSpec.java                      -- Query specification
        SetSchemaRequest.java                -- Schema definition
        ...
    service/java/com/android/server/appsearch/
        AppSearchManagerService.java         -- System server
        external/localstorage/
            AppSearchImpl.java               -- Local storage engine
```

### 51.8.1 Architecture

```mermaid
graph TB
    subgraph "App Process"
        APP[Application]
        ASM[AppSearchManager]
        SESS[AppSearchSession]
    end

    subgraph "AppSearch Module"
        ASMS[AppSearchManagerService]
        IMPL["AppSearchImpl<br/>IcingSearchEngine"]
        INDEX[Full-Text Index]
        SCHEMA[Schema Store]
    end

    APP --> ASM
    ASM -- "Binder IPC" --> ASMS
    ASM --> SESS
    SESS -- "CRUD operations" --> ASMS
    ASMS --> IMPL
    IMPL --> INDEX
    IMPL --> SCHEMA
```

### 51.8.2 Core Concepts

From the `AppSearchManager` Javadoc:

```java
// packages/modules/AppSearch/framework/java/android/app/appsearch/AppSearchManager.java

// AppSearch is an offline, on-device search library for managing structured
// data featuring:
// - APIs to index and retrieve data via full-text search
// - An API for applications to explicitly grant read-access permission of
//   their data to other applications
// - An API for applications to opt into or out of having their data displayed
//   on System UI surfaces
```

**Key abstractions:**

| Concept | Description |
|---------|-------------|
| **Database** | Isolated per-app search namespace, created via `SearchContext` |
| **Schema** | Defines document types and their properties (like SQL DDL) |
| **GenericDocument** | A document instance with namespace, ID, properties, and score |
| **SearchSpec** | Query parameters: text query, filters, ranking strategy |
| **Visibility** | Per-schema access control for cross-app search |

### 51.8.3 Schema Definition

```java
AppSearchSchema emailSchemaType = new AppSearchSchema.Builder("Email")
    .addProperty(new StringPropertyConfig.Builder("subject")
       .setCardinality(PropertyConfig.CARDINALITY_OPTIONAL)
       .setIndexingType(PropertyConfig.INDEXING_TYPE_PREFIXES)
       .setTokenizerType(PropertyConfig.TOKENIZER_TYPE_PLAIN)
   .build()
).build();
```

### 51.8.4 Document Indexing

```java
GenericDocument email = new GenericDocument.Builder<>(NAMESPACE, ID, "Email")
    .setPropertyString("subject", EMAIL_SUBJECT)
    .setScore(EMAIL_SCORE)
    .build();

PutDocumentsRequest request = new PutDocumentsRequest.Builder()
    .addGenericDocuments(email)
    .build();
session.put(request, executor, callback);
```

### 51.8.5 Search

```java
SearchSpec spec = new SearchSpec.Builder()
    .addFilterSchemas("Email")
    .setRankingStrategy(SearchSpec.RANKING_STRATEGY_RELEVANCE_SCORE)
    .build();

SearchResults results = session.search("important meeting", spec);
```

### 51.8.6 The IcingSearchEngine

Under the hood, the IcingSearchEngine, a C++ library, backs AppSearch.
This library provides:

- Full-text indexing with BM25F scoring
- Prefix matching
- Namespace-based isolation
- Integer and document-level indexing
- Query syntax with boolean operators

### 51.8.7 Visibility and Access Control

AppSearch enforces visibility at the schema level:

```java
SetSchemaRequest.Builder builder = new SetSchemaRequest.Builder();
builder.addSchemas(emailSchemaType);
builder.setSchemaTypeVisibilityForPackage(
        "Email",
        /* visible= */ true,
        new PackageIdentifier("com.example.reader", sigDigest));
builder.setSchemaTypeDisplayedBySystem("Email", /* displayed= */ true);
```

Three visibility levels:

- **Package visibility**: Specific packages can read documents of a type
- **System visibility**: System-designated querier can access for system UI
- **Self-only**: Default, only the indexing app can query

### 51.8.8 Global Search

Apps with the `READ_GLOBAL_APP_SEARCH_DATA` permission (typically system apps)
can search across all packages' visible data:

```mermaid
graph TB
    subgraph "App A Database"
        A_EMAILS[Email documents]
        A_CONTACTS[Contact documents]
    end

    subgraph "App B Database"
        B_NOTES[Note documents]
        B_TASKS[Task documents]
    end

    subgraph "AppSearch Service"
        INDEX["Unified Index<br/>(IcingSearchEngine)"]
        VIS[Visibility Filter]
    end

    subgraph "System App"
        QUERIER["Global Search<br/>Querier"]
    end

    A_EMAILS --> INDEX
    A_CONTACTS --> INDEX
    B_NOTES --> INDEX
    B_TASKS --> INDEX
    QUERIER --> VIS
    VIS --> INDEX
```

### 51.8.9 AppSearch and AppFunctions Integration

When AppFunctions indexes function metadata, it creates documents of type
`AppFunctionStaticMetadata` in AppSearch. Agents discover functions by:

1. Opening a global search session
2. Querying for `AppFunctionStaticMetadata` documents
3. Extracting `functionIdentifier` and schema information
4. Using these to construct `ExecuteAppFunctionRequest`

```mermaid
sequenceDiagram
    participant Agent as AI Agent
    participant AS as AppSearch
    participant AFM as AppFunctionManager

    Agent->>AS: search("CreateNote", AppFunctionStaticMetadata)
    AS-->>Agent: doc with functionId and schema
    Agent->>AFM: executeAppFunction(targetPkg, functionId)
    AFM-->>Agent: ExecuteAppFunctionResponse
```

### 51.8.10 AppSearch Query Syntax

AppSearch supports a rich query language:

| Feature | Example | Description |
|---------|---------|-------------|
| Full-text | `"important meeting"` | Match documents containing these terms |
| Boolean AND | `term1 AND term2` | Both terms must match |
| Boolean OR | `term1 OR term2` | Either term matches |
| Negation | `NOT term` | Exclude documents with term |
| Prefix | `meet*` | Prefix matching |
| Property restrict | `subject:meeting` | Match in specific property |
| Semantic search | `semanticSearch(...)` | Vector similarity search |

The AST (Abstract Syntax Tree) for queries is represented by node classes:

```
packages/modules/AppSearch/framework/java/external/android/app/appsearch/ast/
    FunctionNode.java
    NegationNode.java
    query/SearchNode.java
    query/SemanticSearchNode.java
    query/HasPropertyNode.java
    operators/ComparatorNode.java
    operators/PropertyRestrictNode.java
```

### 51.8.11 GenericDocument Deep Dive

The `GenericDocument` is the foundational data type shared between AppSearch
and AppFunctions:

```java
// packages/modules/AppSearch/framework/java/external/android/app/appsearch/GenericDocument.java

GenericDocument doc = new GenericDocument.Builder<>(namespace, id, schemaType)
    .setPropertyString("name", "John")
    .setPropertyLong("age", 30)
    .setPropertyDouble("score", 0.95)
    .setPropertyBoolean("active", true)
    .setPropertyBytes("avatar", imageBytes)
    .setPropertyDocument("address", addressDoc)
    .setScore(100)
    .setTtlMillis(TimeUnit.DAYS.toMillis(30))
    .setCreationTimestampMillis(System.currentTimeMillis())
    .build();
```

Properties support multiple cardinalities:

- `CARDINALITY_REQUIRED` -- Exactly one value
- `CARDINALITY_OPTIONAL` -- Zero or one value
- `CARDINALITY_REPEATED` -- Zero or more values

### 51.8.12 AppSearchImpl and IcingSearchEngine

The `AppSearchImpl` class wraps the native IcingSearchEngine:

```
packages/modules/AppSearch/service/java/com/android/server/appsearch/
    external/localstorage/AppSearchImpl.java
```

IcingSearchEngine provides:

- BM25F scoring for relevance ranking
- Inverted index for fast full-text search
- Forward index for property retrieval
- Namespace-based isolation
- TTL-based automatic document expiry
- Schema migration support

### 51.8.13 Observer API

Apps can register observers to be notified of changes:

```java
// packages/modules/AppSearch/framework/java/android/app/appsearch/GlobalSearchSession.java
globalSearchSession.registerObserverCallback(
        "com.example.app",
        new ObserverSpec.Builder().addFilterSchemas("Email").build(),
        executor,
        new ObserverCallback() {
            @Override
            public void onSchemaChanged(SchemaChangeInfo info) { ... }
            @Override
            public void onDocumentChanged(DocumentChangeInfo info) { ... }
        });
```

This is how the AppFunctions system monitors for metadata changes -- the
service registers an observer in AppSearch and reacts to
`AppFunctionStaticMetadata` document changes.

### 51.8.14 IcingSearchEngine Internals

`AppSearchImpl` wraps the native IcingSearchEngine through a JNI boundary.
The engine provides a complete search stack implemented in C++:

```java
// packages/modules/AppSearch/service/java/com/android/server/appsearch/
//   external/localstorage/AppSearchImpl.java
@WorkerThread
public final class AppSearchImpl implements Closeable {
    @GuardedBy("mReadWriteLock")
    IcingSearchEngineInterface mIcingSearchEngineLocked;

    // Thread safety: ReadWriteLock separating query (READ) from mutation (WRITE)
    private final ReadWriteLock mReadWriteLock = new ReentrantReadWriteLock();

    // Caches for performance
    private final SchemaCache mSchemaCacheLocked = new SchemaCache();
    private final NamespaceCache mNamespaceCacheLocked = new NamespaceCache();
    private volatile DocumentLimiter mDocumentLimiterLocked;
}
```

**Prefix-Based Isolation:**

`AppSearchImpl` achieves per-package, per-database isolation within a single
IcingSearchEngine instance by prefixing all schema types, namespaces, and
document IDs:

```mermaid
graph TB
    subgraph "App A, Database 'mail'"
        A_TYPE["Schema: Email"]
        A_NS["Namespace: inbox"]
        A_DOC["Doc ID: msg123"]
    end

    subgraph "IcingSearchEngine (physical storage)"
        I_TYPE["Schema: com.app.a$mail/Email"]
        I_NS["Namespace: com.app.a$mail/inbox"]
        I_DOC["Doc ID: com.app.a$mail/inbox#msg123"]
    end

    subgraph "App B, Database 'notes'"
        B_TYPE["Schema: Note"]
        B_NS["Namespace: personal"]
        B_DOC["Doc ID: note456"]
    end

    subgraph "IcingSearchEngine (same instance)"
        J_TYPE["Schema: com.app.b$notes/Note"]
        J_NS["Namespace: com.app.b$notes/personal"]
        J_DOC["Doc ID: com.app.b$notes/personal#note456"]
    end

    A_TYPE -->|"addPrefix()"| I_TYPE
    A_NS -->|"addPrefix()"| I_NS
    A_DOC -->|"addPrefix()"| I_DOC
    B_TYPE -->|"addPrefix()"| J_TYPE
    B_NS -->|"addPrefix()"| J_NS
    B_DOC -->|"addPrefix()"| J_DOC
```

When retrieving results, `removePrefix()` and `removePrefixesFromDocument()`
strip the prefix so callers never see the internal naming.

**Converter Layer:**

A set of converter classes translate between the Java AppSearch API types and
Icing protobuf types:

| Converter | Direction |
|---|---|
| `GenericDocumentToProtoConverter` | `GenericDocument` <-> `DocumentProto` |
| `SchemaToProtoConverter` | `AppSearchSchema` <-> `SchemaTypeConfigProto` |
| `SearchSpecToProtoConverter` | `SearchSpec` <-> `SearchSpecProto` + `ScoringSpecProto` + `ResultSpecProto` |
| `SearchResultToProtoConverter` | `SearchResultProto` -> `SearchResult` |
| `SetSchemaResponseToProtoConverter` | `SetSchemaResultProto` -> `SetSchemaResponse` |
| `BlobHandleToProtoConverter` | `AppSearchBlobHandle` <-> `BlobProto` |

**Scoring and Ranking:**

IcingSearchEngine supports multiple ranking strategies:

| Strategy | Description |
|---|---|
| `RANKING_STRATEGY_RELEVANCE_SCORE` | BM25F text relevance |
| `RANKING_STRATEGY_CREATION_TIMESTAMP` | Newest first |
| `RANKING_STRATEGY_DOCUMENT_SCORE` | App-provided score |
| `RANKING_STRATEGY_USAGE_COUNT` | Number of usage reports |
| `RANKING_STRATEGY_USAGE_LAST_USED_TIMESTAMP` | Most recently used |
| `RANKING_STRATEGY_JOIN_AGGREGATE_SCORE` | Score from joined docs |

BM25F (Best Matching 25 with Field weighting) is the default relevance
algorithm.  It considers term frequency, inverse document frequency, and
document length normalization across indexed properties with configurable
field weights.

**Optimization:**

`AppSearchImpl` periodically optimizes the Icing index:

```java
@VisibleForTesting static final int CHECK_OPTIMIZE_INTERVAL = 100;
// After every 100 mutations, check GetOptimizeInfoResult
// If significant space can be reclaimed, run optimize()
```

Optimization compacts the index, removing tombstoned documents and
rebuilding internal data structures.

### 51.8.15 Schema Management Deep Dive

Schema management is a critical concern because schema changes can break
existing documents.  `AppSearchImpl.setSchema()` handles migrations:

```mermaid
sequenceDiagram
    participant App
    participant ASMS as AppSearchManagerService
    participant Impl as AppSearchImpl
    participant Icing as IcingSearchEngine

    App->>ASMS: setSchema(SetSchemaRequest)
    ASMS->>Impl: setSchema(prefix, schemas, visibilityConfigs)
    Impl->>Impl: Add prefix to all schema types
    Impl->>Icing: setSchema(SchemaProto, forceOverride?)

    alt Compatible change (add optional property)
        Icing-->>Impl: SUCCESS
        Impl->>Impl: Update SchemaCache
    else Incompatible change (remove required property)
        Icing-->>Impl: SetSchemaResult with incompatibleTypes
        Impl-->>App: SetSchemaResponse with migrationTypes
        Note over App: App provides Migrator to transform docs
    end
```

Incompatible schema changes include:

- Removing a property
- Changing cardinality from OPTIONAL to REQUIRED
- Changing property data type
- Changing indexing type on an existing property

For each incompatible type, the app can provide a `Migrator` that transforms
documents from the old schema to the new one.

### 51.8.16 Visibility Store Architecture

The `VisibilityStore` manages per-schema access control within
`AppSearchImpl`:

```
packages/modules/AppSearch/service/java/com/android/server/appsearch/
  external/localstorage/visibilitystore/
    VisibilityStore.java                  -- Stores visibility configs
    VisibilityChecker.java                -- Interface for permission checks
    VisibilityUtil.java                   -- Resolution logic
    CallerAccess.java                     -- Encapsulates caller identity
    VisibilityToDocumentConverter.java    -- Persists configs as documents
    VisibilityStoreMigrationHelperFromV0.java  -- V0 -> V1 migration
    VisibilityStoreMigrationHelperFromV1.java  -- V1 -> V2 migration
```

Visibility is stored as AppSearch documents themselves, using a special
internal database.  When a global search query is executed, `VisibilityUtil`
filters results by checking:

1. **Package visibility** -- Is the querying package in the schema's allowed
   package list, verified by signature digest?

2. **System visibility** -- Does the querier hold the role/permission
   designated for system UI access?

3. **Self-access** -- Is the querier the same package that indexed the
   schema?

```mermaid
graph TB
    Q["Global Search Query"]
    Q --> VU["VisibilityUtil.isSchemaSearchableByCaller()"]

    VU --> C1{"Same package?"}
    C1 -->|"Yes"| ALLOW["Allow"]
    C1 -->|"No"| C2{"Package in<br/>visibility list?"}
    C2 -->|"Yes, signature matches"| ALLOW
    C2 -->|"No"| C3{"System querier<br/>with permission?"}
    C3 -->|"Yes"| C4{"Schema displayed<br/>by system?"}
    C4 -->|"Yes"| ALLOW
    C4 -->|"No"| DENY["Deny"]
    C3 -->|"No"| DENY
```

### 51.8.17 Blob Storage

AppSearch supports storing binary large objects (BLOBs) alongside documents
through `AppSearchBlobHandle`:

```java
// AppSearchImpl wraps IcingSearchEngine's blob support:
// - BlobProto for storage
// - BlobHandleToProtoConverter for conversion
// - NamespaceBlobStorageInfoProto for storage statistics
```

BLOBs are stored in a dedicated directory (`mBlobFilesDir`) separate from
the index, with `ParcelFileDescriptor` used for efficient transfer across
process boundaries.

### 51.8.18 Thread Safety and Locking Model

`AppSearchImpl` uses a `ReentrantReadWriteLock` to achieve high query
throughput while maintaining data consistency:

```mermaid
graph TB
    subgraph "READ Lock (concurrent)"
        Q1["search()"]
        Q2["getDocument()"]
        Q3["getSchema()"]
        Q4["getStorageInfo()"]
        Q5["getNamespaces()"]
    end

    subgraph "WRITE Lock (exclusive)"
        W1["setSchema()"]
        W2["putDocument()"]
        W3["remove()"]
        W4["removeByQuery()"]
        W5["optimize()"]
        W6["reset()"]
        W7["close()"]
    end

    RWL["ReentrantReadWriteLock"]
    Q1 --> RWL
    Q2 --> RWL
    Q3 --> RWL
    W1 --> RWL
    W2 --> RWL
    W5 --> RWL
```

All read operations (queries, document retrieval, schema inspection) run
concurrently under the READ lock.  All mutating operations (schema changes,
document puts/deletes, optimization) require the exclusive WRITE lock.  The
`@WorkerThread` annotation enforces that no AppSearch operations run on the
main thread.

### 51.8.19 Document Lifecycle and TTL

Documents in AppSearch have a configurable time-to-live:

```java
GenericDocument doc = new GenericDocument.Builder<>(namespace, id, schemaType)
    .setTtlMillis(TimeUnit.DAYS.toMillis(30))  // Expire after 30 days
    .setCreationTimestampMillis(System.currentTimeMillis())
    .build();
```

IcingSearchEngine enforces TTL by:

1. Recording `creationTimestampMillis` + `ttlMillis` as the expiry time
2. During `optimize()`, deleting documents past their expiry
3. Excluding expired documents from search results even before optimization

A TTL of 0 means the document never expires (default).

### 51.8.20 Join Queries

AppSearch supports join queries that combine results from two schema types:

```java
JoinSpec joinSpec = new JoinSpec.Builder("referencedPropertyName")
    .setNestedSearch("childQuery", new SearchSpec.Builder().build())
    .setAggregationScoringStrategy(
        JoinSpec.AGGREGATION_SCORING_RESULT_COUNT)
    .build();

SearchSpec spec = new SearchSpec.Builder()
    .setJoinSpec(joinSpec)
    .build();
```

Join queries enable patterns like "find emails with the most attachments"
or "find contacts with recent messages":

```mermaid
graph LR
    subgraph "Parent Documents"
        P1["Email {id: e1}"]
        P2["Email {id: e2}"]
    end

    subgraph "Child Documents"
        C1["Attachment {emailRef: e1}"]
        C2["Attachment {emailRef: e1}"]
        C3["Attachment {emailRef: e2}"]
    end

    C1 -->|"referencedPropertyName"| P1
    C2 -->|"referencedPropertyName"| P1
    C3 -->|"referencedPropertyName"| P2

    subgraph "Join Result"
        R1["Email e1 (score: 2 attachments)"]
        R2["Email e2 (score: 1 attachment)"]
    end
```

### 51.8.21 AppSearchManagerService -- The System Server Layer

`AppSearchManagerService` is the system\_server component that mediates all
AppSearch access:

```java
// packages/modules/AppSearch/service/java/com/android/server/appsearch/
//   AppSearchManagerService.java
```

It handles:

- **Per-user instances**: Maintains separate `AppSearchImpl` instances per
  user profile

- **Permission enforcement**: Validates caller identity and permissions
  before delegating to `AppSearchImpl`

- **Rate limiting**: Enforces API call quotas per-package
- **Statistics collection**: Gathers `InitializeStats`, `PutDocumentStats`,
  `QueryStats`, `SetSchemaStats`, `RemoveStats`, `OptimizeStats` for
  performance monitoring

The statistics pipeline tracks:

| Stat Class | Measures |
|---|---|
| `InitializeStats` | Engine initialisation time, document count |
| `PutDocumentStats` | Indexing latency, document size |
| `QueryStats` | Query latency, result count, ranking time |
| `SetSchemaStats` | Schema migration time, incompatible changes |
| `RemoveStats` | Deletion latency |
| `OptimizeStats` | Optimisation duration, space reclaimed |
| `PersistToDiskStats` | Flush latency |

### 51.8.22 Android 17 QPR2: Bidirectional VM Migration, ANN Maintenance, and Access Hardening

Android 17 QPR2 expands AppSearch's isolated VM storage, vector-index
maintenance, pagination, and access checks:

- **Bidirectional Aegis / AiSeal VM migration.** `IsolatedStorageServiceManager`
  (`packages/modules/AppSearch/service/java/com/android/server/appsearch/isolated_storage_service/IsolatedStorageServiceManager.java:113-138`)
  abstracts VM storage behind `VmBackend` (`VmBackend.java:30-150`) with
  `AegisBackend` and `AiSealBackend`. `DataMigrationUtil`
  (`DataMigrationUtil.java:73-74,95-111,137-169`) implements
  `MIGRATE_AEGIS_TO_AISEAL` and reverse `MIGRATE_AISEAL_TO_AEGIS` (which wipes
  AiSeal Icing data on rollback). Both paths are gated by
  `com.android.appsearch.flags.enable_aiseal_isolated_storage`
  (`packages/modules/AppSearch/flags/appsearch.aconfig:752-756`) and DeviceConfig
  `aiseal_storage_enabled` (default `false`).
  `packages/modules/AppSearch/AppSearchAiSealConfig/assets/vm_config.json:7-32`
  configures tenant UIDs `20000` (`com.android.appsearch`) and `20001`
  (`com.android.i18n`).
- **ANN index maintenance and client-side pagination.** Under
  `enable_embedding_approximate_nearest_neighbor` (`appsearch.aconfig:810`),
  `AppSearchMaintenanceService` (`AppSearchMaintenanceService.java:69-80,121-152,326-338`)
  schedules `maintainAnnIndex` jobs on schema or document updates
  (`AppSearchManagerService.java:820,1041,1487`) and cancels them when a user
  stops or is removed. Under `enable_client_side_pagination` (`appsearch.aconfig:796`),
  `AppSearchImpl` enforces client-side page size limits and Java-side page
  buffering (`AppSearchImpl.java:3450,3718,3753`).
- **AppFunctions `accessLevel` and enterprise access hardening.**
  `AppFunctionStaticMetadata`
  (`packages/modules/AppSearch/service/java/com/android/server/appsearch/appsindexer/appsearchtypes/AppFunctionStaticMetadata.java:55,69-71`)
  adds `PROPERTY_ACCESS_LEVEL` (`androidTrusted`, `system`, `self`) matching
  `AppFunctionMetadata.getAccessLevel()` (`enable_restricting_function_callers`).
  `VisibilityCheckerImpl` removes its legacy `AppFunctionManager.getValidAgents()`
  allowlist check, decoupling AppSearch from `AppFunctionManager`. Under
  `enable_restrict_enterprise_access_without_policy` (`appsearch.aconfig:971`),
  `VisibilityCheckerImpl.java:447-452` requires `INTERACT_ACROSS_USERS_FULL` when
  accessing `ENTERPRISE_ACCESS` schemas without an enterprise policy permission.
- **Package-level AppFunctions caps, blocking migration, delete propagation, and schema deduping.**
  Four `cp3a`/`cp4a` flags in `packages/modules/AppSearch/flags/appsearch.aconfig`
  harden indexing and storage. `enable_app_functions_package_level_limit` (`cp3a`
  enabled, `:818`) enforces the per-package AppFunctions cap cumulatively across
  all XML resources in `AppFunctionsIndexerUtil.java:283,308`.
  `enable_isolated_storage_blocking_migration` (`cp4a` enabled, `:863`)
  switches `AppSearchUserInstanceManager` (`:1191,1269`) to blocking
  `getUserInstance()` during forward and reverse migration to eliminate races.
  `enable_delete_propagation_rw` (`cp4a` enabled, `:717`) enables read-write
  delete propagation in `IcingOptionsConfig`, `VisibilityStore`, and
  `HandleExpiredDocumentsAlarmListener`. `enable_schema_definition_deduping`
  (`cp4a` enabled, `:803`) deduplicates property definitions in `IcingOptionsConfig`.

#### AppSearch VM Backend Migration Path in Android 17 QPR2

```mermaid
flowchart LR
    HOST["Host Icing Storage"] -->|"MIGRATE_HOST_TO_VM"| AEGIS["AegisBackend<br/>(IsolatedStorageService)"]
    AEGIS -->|"MIGRATE_AEGIS_TO_AISEAL<br/>(enable_aiseal_isolated_storage)"| AISEAL["AiSealBackend<br/>(AppSearchAiSealConfig uid 20000)"]
    AISEAL -->|"MIGRATE_AISEAL_TO_AEGIS<br/>(wipe AiSeal Icing)"| AEGIS
```

---

## 51.9 AdServices

The AdServices Mainline module provides advertising APIs under the Privacy
Sandbox initiative.

> **Android 17 QPR2 status: on-device teardown.** Under
> `com.android.adservices.flags.adservices_deprecated`
> (`packages/modules/AdServices/adservices/flags/adservices_flags.aconfig:20-26`)
> and `sdk_sandbox_api_deprecation`
> (`packages/modules/AdServices/sdksandbox/flags/sandbox_app_flags.aconfig:12-17`),
> Android 17 QPR2 deletes the core on-device execution classes for Topics,
> AdSelection, Protected Signals, and SDK Sandbox. `TopicsServiceImpl`
> (`adservices/service-core/java/com/android/adservices/service/topics/TopicsServiceImpl.java:49-96`),
> `AdSelectionServiceImpl`, `CustomAudienceServiceImpl`,
> `ProtectedSignalsServiceImpl`, and `MeasurementServiceImpl` drop their
> kill-switches and unconditionally return `STATUS_ADSERVICES_DISABLED`. Subsections
> 51.9.1–51.9.13 below preserve the pre-teardown (Android 13–17 r1) internal
> design for reference.

**Source tree (Android 17 QPR2):**

```
packages/modules/AdServices/
    adservices/
        framework/java/android/adservices/
            topics/TopicsManager.java                 -- Topics API client stub
            customaudience/CustomAudienceManager.java -- Protected Audiences client stub
        service-core/java/com/android/adservices/service/
            topics/TopicsServiceImpl.java             -- Returns STATUS_ADSERVICES_DISABLED
            adselection/AdSelectionServiceImpl.java   -- Returns STATUS_ADSERVICES_DISABLED
            customaudience/CustomAudienceServiceImpl.java
            signals/ProtectedSignalsServiceImpl.java
        apk/                                          -- Service entry points
    sdksandbox/                                       -- SDK Runtime sandbox (deprecation stubs)
```

### 51.9.1 Architecture

Before the Android 17 QPR2 teardown, the AdServices module wired its components
as follows:

```mermaid
graph TB
    subgraph "App / SDK"
        APP[App or Ad SDK]
        TM[TopicsManager]
        CAM[CustomAudienceManager]
    end

    subgraph "AdServices Module"
        TS[Topics Service]
        TW[TopicsWorker]
        CLASSIFIER[On-Device Classifier]
        PA["Protected Audiences<br/>FLEDGE"]
        MODEL["ML Model<br/>App-to-Topic mapping"]
    end

    subgraph "SDK Sandbox"
        SDK[Sandboxed SDK Runtime]
    end

    APP --> TM
    APP --> CAM
    TM -- "Binder" --> TS
    CAM -- "Binder" --> PA
    TS --> TW
    TW --> CLASSIFIER
    CLASSIFIER --> MODEL
    APP --> SDK
```

### 51.9.2 Topics API

Prior to QPR2 teardown, the Topics API classified apps into interest categories
using an on-device ML classifier (`TopicsServiceImpl` now returns
`STATUS_ADSERVICES_DISABLED`):

```java
// packages/modules/AdServices/adservices/framework/java/
//   android/adservices/topics/TopicsManager.java

@RequiresApi(Build.VERSION_CODES.S)
public final class TopicsManager {
    @RequiresPermission(ACCESS_ADSERVICES_TOPICS)
    public void getTopics(
            @NonNull GetTopicsRequest getTopicsRequest,
            @NonNull @CallbackExecutor Executor executor,
            @NonNull OutcomeReceiver<GetTopicsResponse, Exception> callback) {
```

The pre-teardown classifier ran entirely on-device:

1. The system downloaded a taxonomy of ~450 topics
2. An ML model mapped app package names to topic categories
3. Each epoch (~1 week), the system recorded which topics the user's apps mapped to
4. When an SDK called `getTopics()`, it received a privacy-safe selection of
   topics with noise added

### 51.9.3 Protected Audiences (FLEDGE)

Before the QPR2 teardown, Protected Audiences ran ad auctions on-device
(`AdSelectionServiceImpl` and `CustomAudienceServiceImpl` now return
`STATUS_ADSERVICES_DISABLED`):

```mermaid
sequenceDiagram
    participant Buyer as Ad Buyer SDK
    participant CAM as CustomAudienceManager
    participant Service as AdServices
    participant Seller as Ad Seller

    Buyer->>CAM: joinCustomAudience(audience)
    Note over Service: Audience stored on-device

    Seller->>Service: selectAds(adSelectionConfig)
    Service->>Service: Run bidding logic (JavaScript in sandbox)
    Service->>Service: Run scoring logic
    Service-->>Seller: AdSelectionOutcome
```

### 51.9.4 SDK Sandbox

AdServices introduced the SDK Runtime sandbox (deprecated behind
`sdk_sandbox_api_deprecation` in QPR2):

```
packages/modules/AdServices/sdksandbox/
    framework/    -- SDK sandbox framework
    SdkSandbox/   -- Sandbox process
    service/      -- Sandbox service
```

Before teardown, third-party SDKs ran in a separate process with restricted
permissions, preventing unauthorized data collection.

### 51.9.5 Topics Classification Pipeline

In the pre-teardown design, the on-device topics classifier followed this pipeline:

```mermaid
graph TB
    A[App Usage Data] --> B["Epoch Computation<br/>Weekly"]
    B --> C{"For each app used<br/>this epoch"}
    C --> D["ML Classifier<br/>App -> Topics mapping"]
    D --> E["User Interest Topics<br/>for this epoch"]
    E --> F["Store Top Topics<br/>Last 3 epochs"]

    G["getTopics() API call"] --> H{Random selection}
    H --> I["Return 1 topic<br/>from past epoch"]
    H --> J["Return random topic<br/>(5% noise)"]
```

The pre-teardown classifier used a pre-trained ML model that mapped app package
names to a fixed taxonomy of about 450 topics. The shipped `labels_topics.txt`
had 446 labels. The model was downloaded and updated through the AdServices
module.

Pre-teardown privacy mechanisms:

- **Epoch-based**: Topics were computed weekly, not per-access
- **Top-K selection**: Only the top topics per epoch were stored
- **Random noise**: 5% of returned topics were random
- **Per-caller isolation**: Different SDKs saw different topic selections
- **User controls**: Users could view and remove topics in Settings

### 51.9.6 Protected Audiences (FLEDGE) Deep Dive

Before QPR2 removal, the Protected Audiences API ran a full ad auction
on-device:

```mermaid
graph TB
    subgraph "Buyer Phase"
        B1["Custom Audience 1<br/>from Buyer A"]
        B2["Custom Audience 2<br/>from Buyer B"]
        BID1["generateBid.js<br/>Buyer A"]
        BID2["generateBid.js<br/>Buyer B"]
    end

    subgraph "Seller Phase"
        SCORE["scoreAd.js<br/>Seller"]
        REPORT["reportResult.js<br/>Reporting"]
    end

    subgraph "On-Device Auction"
        AUCTION[Ad Selection Engine]
    end

    B1 --> BID1
    B2 --> BID2
    BID1 --> AUCTION
    BID2 --> AUCTION
    AUCTION --> SCORE
    SCORE --> REPORT
    REPORT --> WINNER[Winning Ad]
```

Key components:

- **Custom Audience**: User interest group, stored on-device
- **Bidding Logic**: JavaScript functions that run in a sandboxed environment
- **Scoring Logic**: Seller-provided JavaScript that ranks bids
- **Reporting**: Privacy-preserving impression reporting

All JavaScript execution happened in a sandboxed environment with no network
access during the auction. This prevented information leakage between the
bidding and scoring phases.

### 51.9.7 Attribution Reporting

Prior to QPR2 (`MeasurementServiceImpl` now returns
`STATUS_ADSERVICES_DISABLED`), AdServices included attribution reporting that
linked ad impressions to conversions while preserving privacy:

```mermaid
sequenceDiagram
    participant Publisher as Publisher App
    participant AdServices as AdServices Module
    participant Advertiser as Advertiser App

    Publisher->>AdServices: registerSource(impression)
    Note over AdServices: Store impression locally

    Advertiser->>AdServices: registerTrigger(conversion)
    Note over AdServices: Match with stored impression

    AdServices->>AdServices: Apply privacy noise
    AdServices->>AdServices: Schedule delayed report
    AdServices-->>Publisher: Aggregated report (after delay)
```

### 51.9.8 AdServices Module Structure

The pre-teardown module layout before Android 17 QPR2 cleanup:

```
packages/modules/AdServices/
    adservices/
        framework/         -- Public APIs (Topics, FLEDGE, Attribution)
        service-core/      -- Core service logic
        service/           -- System service
        libraries/         -- Shared libraries
        clients/           -- Client libraries for callers
        flags/             -- Feature flags
    sdksandbox/
        framework/         -- SDK Runtime APIs
        SdkSandbox/        -- Sandbox implementation
        service/           -- Sandbox system service
    apex/                  -- APEX module packaging
```

---

### 51.9.9 Comparison of AI Privacy Mechanisms

A comparison of privacy approaches across AOSP AI subsystems:

```mermaid
graph TB
    subgraph "Process Isolation"
        ODI["OnDeviceIntelligence<br/>isolatedProcess=true"]
        FC["Federated Compute<br/>IsolatedTrainingService"]
        SDK["SDK Sandbox<br/>SdkSandbox"]
    end

    subgraph "Data Minimization"
        TOPICS["Topics API<br/>K-anonymity + noise"]
        FLEDGE["FLEDGE<br/>On-device auction"]
        ATTR["Attribution<br/>Aggregation + delay"]
    end

    subgraph "Access Control"
        AF["AppFunctions<br/>Allowlist + permissions"]
        CC["Computer Control<br/>User approval + target restriction"]
        CAP["Content Capture<br/>System-only + allowlist"]
    end
```

| Subsystem | Isolation | Encryption | Noise | User Consent |
|-----------|-----------|------------|-------|-------------|
| OnDeviceIntelligence | Process | N/A | N/A | Permission |
| Federated Compute | Process | Secure aggregation | Differential privacy | N/A |
| Topics API | N/A | N/A | 5% random | Settings |
| FLEDGE | JavaScript sandbox | N/A | N/A | Opt-out |
| AppFunctions | N/A | N/A | N/A | Permission + allowlist |
| Computer Control | Virtual display | N/A | N/A | Per-session user approval |
| Content Capture | Process | N/A | N/A | Global toggle |

### 51.9.10 Topics API Classification Pipeline Deep Dive (Pre-Teardown Architecture)

> **Android 17 QPR2 removal note.** In Android 17 QPR2, `TopicsWorker`,
> `EpochManager`, `EpochJob`, `OnDeviceClassifier`, and `ClassifierManager` were
> deleted from `service-core/.../topics/`. Only `TopicsServiceImpl` remains,
> returning `STATUS_ADSERVICES_DISABLED`. The walkthrough below describes the
> pre-teardown (Android 13–17 r1) pipeline.

The Topics classification pipeline was orchestrated by `EpochManager`, which
ran epoch computation as a scheduled job. The complete data flow from app
usage to topic delivery involved several classes:

```
packages/modules/AdServices/adservices/service-core/java/com/android/adservices/service/topics/
  TopicsWorker.java          -- API implementation, thread-safe singleton
  EpochManager.java          -- Epoch computation orchestrator
  CacheManager.java          -- In-memory topic cache
  BlockedTopicsManager.java  -- User-blocked topics
  AppUpdateManager.java      -- App install/uninstall handling
  EncryptionManager.java     -- Topic encryption for transport
  classifier/
    Classifier.java          -- Classification interface
    ClassifierManager.java   -- Classifier selection
    OnDeviceClassifier.java  -- TFLite BERT-based classifier
    PrecomputedClassifier.java -- Lookup-table classifier
    ModelManager.java        -- ML model lifecycle
    ClassifierInputManager.java -- Input preprocessing
    Preprocessor.java        -- Text preprocessing
```

**EpochManager -- The Computation Engine:**

`EpochManager` maintains a database of per-epoch computations:

```java
// packages/modules/AdServices/adservices/service-core/java/com/android/adservices/service/topics/
//   EpochManager.java
public class EpochManager {
    // Tables tracked for garbage collection:
    // - AppClassificationTopicsContract  -- app -> topics mapping per epoch
    // - TopTopicsContract                -- top topics per epoch
    // - ReturnedTopicContract            -- topics returned to callers
    // - UsageHistoryContract             -- SDK usage per epoch
    // - AppUsageHistoryContract          -- app usage per epoch
    // - TopicContributorsContract        -- which apps contributed to each topic
}
```

**Epoch Computation Flow:**

```mermaid
sequenceDiagram
    participant JM as EpochJobService
    participant EM as EpochManager
    participant CM as ClassifierManager
    participant OD as OnDeviceClassifier
    participant DB as TopicsDao

    JM->>EM: processEpoch()
    EM->>DB: retrieveAppSdksUsageMap(currentEpoch)
    DB-->>EM: Set<AppInfo>

    EM->>CM: classify(appPackageNames)
    CM->>OD: classify(apps)
    Note over OD: BertNLClassifier.classify()<br/>Maps package name -> topic IDs
    OD-->>CM: Map<App, List<Topic>>
    CM-->>EM: appClassificationTopics

    EM->>EM: computeTopTopics(appTopics, numTopTopics=5, numRandom=1)
    Note over EM: Count topic frequency across apps<br/>Select top-5 by frequency<br/>Add 1 random topic as noise

    EM->>DB: persistTopTopics(epoch, topTopics)
    EM->>DB: persistAppClassificationTopics(epoch, appTopics)
    EM->>DB: persistTopicContributors(epoch, contributorMap)

    EM->>EM: garbageCollectOutdatedEpochData(currentEpochId)
    Note over EM: Remove data older than<br/>lookBackEpochs (default: 3)
```

**Dual Classifier Strategy:**

The `ClassifierManager` supports two classifiers and selects based on
configuration:

```mermaid
graph TB
    CM["ClassifierManager"]

    CM -->|"Flag: ON_DEVICE"| OD["OnDeviceClassifier<br/>TFLite BERT model"]
    CM -->|"Flag: PRECOMPUTED"| PC["PrecomputedClassifier<br/>Server-side lookup table"]
    CM -->|"Flag: PRECOMPUTED_THEN_ON_DEVICE<br/>(default)"| BOTH["Precomputed first;<br/>on-device only for apps<br/>it could not classify"]

    OD --> BERT["BertNLClassifier<br/>(TFLite Task Library)"]
    BERT --> MODEL["Downloaded TFLite Model"]

    PC --> TABLE["Precomputed<br/>App -> Topic Map"]
    TABLE --> ASSET["Downloaded from server"]
```

The on-device classifier uses TensorFlow Lite's `BertNLClassifier`:

```java
// packages/modules/AdServices/adservices/service-core/java/com/android/adservices/service/topics/
//   classifier/OnDeviceClassifier.java
public class OnDeviceClassifier implements Classifier {
    private BertNLClassifier mBertNLClassifier;  // TFLite BERT model
    private ImmutableList<Integer> mLabels;       // Topic ID label set

    // classify() preprocesses app info, runs inference,
    // maps output categories to Topic IDs
}
```

The model and labels are managed by `ModelManager`, which downloads assets
from the server and tracks version information.  The `ClassifierInputManager`
and `Preprocessor` prepare app metadata (package name, app title,
description) as input text for the BERT model.

**Topic Delivery with Privacy:**

When `TopicsManager.getTopics()` is called:

```mermaid
sequenceDiagram
    participant SDK as Ad SDK
    participant TW as TopicsWorker
    participant CM as CacheManager
    participant BM as BlockedTopicsManager
    participant EM as EncryptionManager

    SDK->>TW: getTopics(request)
    TW->>TW: Acquire READ lock
    TW->>CM: getTopicsForCaller(sdkName, epoch-1..epoch-3)

    CM->>CM: For each past epoch:<br/>1. Get top topics<br/>2. Select topic assigned to this SDK<br/>3. Apply 5% random substitution

    CM-->>TW: List<CombinedTopic>

    TW->>BM: filterBlockedTopics(topics)
    BM-->>TW: filteredTopics

    TW->>EM: encryptTopics(filteredTopics)
    Note over EM: HpkeEncrypter encrypts<br/>each topic for transport
    EM-->>TW: List<EncryptedTopic>

    TW-->>SDK: GetTopicsResult(topics, encryptedTopics)
```

**TopicsWorker Thread Safety:**

`TopicsWorker` uses a `ReentrantReadWriteLock` to allow concurrent reads
while serializing writes:

| Operation | Lock |
|---|---|
| `getTopics()` | READ |
| `computeEpoch()` | WRITE |
| `handleAppUninstallation()` | WRITE |
| `loadCache()` | WRITE |

### 51.9.11 Protected Audiences Auction Architecture (Pre-Teardown Architecture)

> **Android 17 QPR2 removal note.** In Android 17 QPR2, `OnDeviceAdSelectionRunner`,
> `AdBidGenerator`, `AuctionServerPayloadFormatter`, `PeriodicEncodingJobWorker`,
> and `UpdateProcessingOrchestrator` were deleted. `AdSelectionServiceImpl`,
> `CustomAudienceServiceImpl`, and `ProtectedSignalsServiceImpl` now return
> `STATUS_ADSERVICES_DISABLED`.

The Protected Audiences (FLEDGE) auction was implemented through a multi-phase
pipeline that executed JavaScript in a sandboxed environment:

```mermaid
graph TB
    subgraph "Phase 1: Custom Audience Management"
        JOIN["joinCustomAudience()"]
        STORE["On-Device Storage"]
        FETCH["BackgroundFetchRunner<br/>Daily update"]
    end

    subgraph "Phase 2: Auction Preparation"
        SEL["selectAds(AdSelectionConfig)"]
        BUYERS["Fetch buyer bidding signals"]
        SELLER_S["Fetch seller scoring signals"]
    end

    subgraph "Phase 3: Bidding (per buyer)"
        GEN_BID["generateBid.js<br/>JavaScript in sandbox"]
        CA_DATA["Custom Audience data"]
        BID_SIG["Buyer signals"]
    end

    subgraph "Phase 4: Scoring"
        SCORE_AD["scoreAd.js<br/>JavaScript in sandbox"]
        SELLER_SIG["Seller signals"]
    end

    subgraph "Phase 5: Reporting"
        REPORT_WIN["reportWin.js<br/>Winner notification"]
        REPORT_RES["reportResult.js<br/>Seller notification"]
    end

    JOIN --> STORE
    STORE --> FETCH
    FETCH -->|"Update bidding logic,<br/>ads, signals"| STORE

    SEL --> BUYERS
    SEL --> SELLER_S
    BUYERS --> GEN_BID
    STORE --> CA_DATA
    CA_DATA --> GEN_BID
    BID_SIG --> GEN_BID
    GEN_BID -->|"Bid + ad"| SCORE_AD
    SELLER_S --> SELLER_SIG
    SELLER_SIG --> SCORE_AD
    SCORE_AD -->|"Winning ad"| REPORT_WIN
    SCORE_AD --> REPORT_RES
```

Key service classes:

```
packages/modules/AdServices/adservices/service-core/java/com/android/adservices/service/
  customaudience/
    CustomAudienceServiceImpl.java       -- joinCustomAudience / leaveCustomAudience
    CustomAudienceImpl.java              -- Core logic
    BackgroundFetchRunner.java           -- Daily update fetch
    BackgroundFetchWorker.java           -- Work scheduling
    CustomAudienceValidator.java         -- Input validation
    CustomAudienceQuantityChecker.java   -- Per-app audience limits
    FetchCustomAudienceImpl.java         -- Server-initiated audiences
```

**Custom Audience Validation:**

Before a custom audience is stored, it passes through a chain of validators:

| Validator | Check |
|---|---|
| `CustomAudienceNameValidator` | Name length and format |
| `CustomAudienceActivationTimeValidator` | Activation not in far future |
| `CustomAudienceExpirationTimeValidator` | Expiration within allowed range |
| `CustomAudienceBiddingLogicUriValidator` | HTTPS URI, correct authority |
| `CustomAudienceDailyUpdateUriValidator` | HTTPS URI for daily refresh |
| `CustomAudienceAdsValidator` | Ad render URIs and metadata |
| `CustomAudienceFieldSizeValidator` | Total size within limits |
| `CustomAudienceUserBiddingSignalsValidator` | Signal data format |
| `CustomAudienceQuantityChecker` | Per-app audience count limit |

**Background Fetch Pipeline:**

`BackgroundFetchRunner` periodically updates custom audience data:

```mermaid
sequenceDiagram
    participant BFS as BackgroundFetchJobService
    participant BFW as BackgroundFetchWorker
    participant BFR as BackgroundFetchRunner
    participant NET as Network

    BFS->>BFW: Schedule daily job
    BFW->>BFR: runBackgroundFetch()

    loop For each Custom Audience
        BFR->>NET: GET dailyUpdateUri
        NET-->>BFR: Updated bidding logic, ads, signals
        BFR->>BFR: Validate updated data
        BFR->>BFR: Store updated Custom Audience
    end

    Note over BFR: Remove expired audiences
```

### 51.9.12 SDK Sandbox Architecture (Pre-Teardown Architecture)

> **Android 17 QPR2 removal note.** In Android 17 QPR2, `sdk_sandbox_api_deprecation`
> cleanup deletes `LoadSdkSession`, `SdkSandboxServiceProvider`,
> `SdkSandboxRestrictionManager`, and `SdkDexVerifier` from
> `packages/modules/AdServices/sdksandbox/`.

The SDK Runtime sandbox isolated third-party advertising SDKs in a separate
process:

```
packages/modules/AdServices/sdksandbox/
  framework/java/android/app/sdksandbox/
    SdkSandboxManager.java              -- Public API for loading SDKs
    SandboxedSdkProvider.java           -- Base class for sandboxed SDKs
    SandboxedSdkContext.java            -- Restricted Context for SDK process
    SandboxedSdk.java                   -- Handle to loaded SDK
    LoadSdkException.java               -- Error reporting
    SharedPreferencesSyncManager.java   -- App->SDK shared prefs sync
  SdkSandbox/                           -- Sandbox process implementation
  service/                              -- System service
```

**SDK Loading Flow:**

```mermaid
sequenceDiagram
    participant App
    participant SSM as SdkSandboxManager
    participant SSS as SdkSandboxService
    participant SBP as SandboxProcess

    App->>SSM: loadSdk(sdkName, params)
    SSM->>SSS: loadSdk(callingPackage, sdkName, params)
    SSS->>SSS: Verify SDK is declared<br/>in app manifest
    SSS->>SBP: Start/bind sandbox process
    SBP->>SBP: Load SDK in isolated ClassLoader
    SBP->>SBP: Create SandboxedSdkContext<br/>(restricted permissions)
    SBP->>SBP: Call SandboxedSdkProvider.onLoadSdk()
    SBP-->>SSS: SandboxedSdk handle
    SSS-->>App: SandboxedSdk (via callback)

    App->>SSM: requestSurfacePackage(sdk)
    SSM->>SBP: Render UI in sandbox
    SBP-->>App: SurfacePackage for embedding
```

**SDK Sandbox Restrictions:**

The `SandboxedSdkContext` imposes strict limits:

| Capability | Allowed |
|---|---|
| Network access | Limited (through AdServices APIs only) |
| Storage access | Isolated per-SDK directory |
| Content providers | Blocked |
| Broadcast receivers | Blocked |
| StartActivity | Not directly; client app starts a sandbox activity via `SdkSandboxManager.startSdkSandboxActivity()` against an SDK-registered `SdkSandboxActivityHandler` |
| Shared preferences | Read-only sync from host app |
| UI rendering | Via SurfacePackage only |

This ensures that advertising SDKs cannot:

- Exfiltrate user data through side channels
- Access the host app's storage or databases
- Launch activities or services independently
- Fingerprint users through system APIs

### 51.9.13 AdServices Module Structure Deep Dive (Pre-Teardown Architecture)

The diagram and flag list below preserve the pre-teardown (Android 13–17 r1)
module structure before Android 17 QPR2 removed the on-device services.

```mermaid
graph TB
    subgraph "APEX Module (com.android.adservices)"
        subgraph "Framework Layer"
            TM_F["TopicsManager"]
            CAM_F["CustomAudienceManager"]
            ATR_F["MeasurementManager<br/>(Attribution)"]
            SSM_F["SdkSandboxManager"]
        end

        subgraph "Service Layer"
            TS_S["TopicsServiceImpl"]
            CAS_S["CustomAudienceServiceImpl"]
            ADS_S["AdSelectionServiceImpl"]
            MS_S["MeasurementServiceImpl"]
        end

        subgraph "Data Layer"
            TD["TopicsDao<br/>(SQLite)"]
            CAD["CustomAudienceDao"]
            ASD["AdSelectionDatabase"]
            MD["MeasurementDbHelper"]
        end

        subgraph "ML / Classification"
            CM_C["ClassifierManager"]
            OD_C["OnDeviceClassifier<br/>(TFLite BERT)"]
            PC_C["PrecomputedClassifier"]
            MM_C["ModelManager"]
        end

        subgraph "SDK Sandbox"
            SSS["SdkSandboxServiceImpl"]
            SBP_S["SandboxProcess"]
            SSP["SandboxedSdkProvider"]
        end
    end

    TM_F --> TS_S
    CAM_F --> CAS_S
    ATR_F --> MS_S
    SSM_F --> SSS
    TS_S --> CM_C
    CM_C --> OD_C
    CM_C --> PC_C
    OD_C --> MM_C
    TS_S --> TD
    CAS_S --> CAD
    ADS_S --> ASD
    MS_S --> MD
    SSS --> SBP_S
    SBP_S --> SSP
```

**Feature Flags:**

AdServices uses extensive feature flagging to control rollout:

```
packages/modules/AdServices/adservices/flags/  -- Feature flag definitions
```

Key flags control:

- Classifier type (on-device vs precomputed vs both)
- Encryption mode for topic transport
- Background fetch intervals for custom audiences
- SDK sandbox enforcement mode
- Attribution reporting windowing parameters

---

## 51.10 Cross-Subsystem Architecture Patterns

### 51.10.1 The Manager-AIDL-Service Pattern

Every AI subsystem in AOSP follows the same three-layer pattern:

```mermaid
graph LR
    subgraph "App Process"
        MGR["*Manager<br/>(@SystemService)"]
    end
    subgraph "system_server"
        STUB["I*Manager.Stub<br/>(AIDL impl)"]
    end
    subgraph "Remote Process"
        SVC["*Service<br/>(abstract base)"]
    end

    MGR -- "Binder IPC" --> STUB
    STUB -- "bindService" --> SVC
```

| Component | AppFunctions | Computer Control | ODI | NNAPI | Content Capture |
|-----------|-------------|-----------------|-----|-------|-----------------|
| Manager | `AppFunctionManager` | `ComputerControlExtensions` | `OnDeviceIntelligenceManager` | C API (no Java manager) | `ContentCaptureManager` |
| AIDL | `IAppFunctionManager` | `IComputerControlSession` | `IOnDeviceIntelligenceManager` | N/A (native) | `IContentCaptureManager` |
| system_server | `AppFunctionManagerServiceImpl` | In VDM service | `OnDeviceIntelligenceManagerService` | N/A (no system_server component; runtime library in-process) | `ContentCaptureManagerService` |
| Remote Service | `AppFunctionService` | Activity on VDisplay | `OnDeviceSandboxedInferenceService` | `IDevice` (HAL) | `ContentCaptureService` |

### 51.10.2 Permission Model Comparison

```mermaid
graph TB
    subgraph "Runtime Permissions"
        P1["EXECUTE_APP_FUNCTIONS<br/>(AppFunctions)"]
        P2["ACCESS_COMPUTER_CONTROL<br/>(Computer Control)"]
        P3["USE_ON_DEVICE_INTELLIGENCE<br/>(ODI)"]
        P4["ACCESS_ADSERVICES_TOPICS<br/>(Topics)"]
    end

    subgraph "Binding Permissions"
        B1["BIND_APP_FUNCTION_SERVICE"]
        B2["BIND_TEXTCLASSIFIER_SERVICE"]
        B3["BIND_ON_DEVICE_SANDBOXED_INFERENCE_SERVICE"]
        B4["BIND_CONTENT_CAPTURE_SERVICE"]
    end

    subgraph "Management Permissions"
        M1["MANAGE_APP_INTERACTION_ACCESS"]
    end
```

### 51.10.3 Data Wire Formats

| Subsystem | Wire Format | Serialization |
|-----------|------------|---------------|
| AppFunctions | `GenericDocument` (AppSearch) | Parcelable |
| Computer Control | `Image` / `VirtualTouchEvent` | Raw pixels / Parcelable |
| ODI | `Bundle` / `PersistableBundle` | Parcelable |
| NNAPI | Shared memory buffers | Native (ashmem/ion) |
| Content Capture | `ContentCaptureEvent` | Parcelable (batched) |
| AppSearch | `GenericDocument` | Parcelable / Icing protobuf |
| Topics | `Topic` | Parcelable |

### 51.10.4 Thread and Executor Patterns

Most AI subsystems dispatch work off the Binder thread pool:

```mermaid
graph TD
    A[Binder Thread Pool] --> B{Dispatch}
    B --> C["THREAD_POOL_EXECUTOR<br/>AppFunctions"]
    B --> D["Executors.newCachedThreadPool<br/>ODI"]
    B --> E["Background Thread<br/>Content Capture"]
    B --> F["Main Executor<br/>AppFunctionService callback"]
```

AppFunctions uses its own `THREAD_POOL_EXECUTOR`:
```java
// frameworks/base/services/appfunctions/.../AppFunctionExecutors.java
static final Executor THREAD_POOL_EXECUTOR = ...;
```

ODI uses multiple cached thread pools for different purposes:
```java
// OnDeviceIntelligenceManagerService.java
private final Executor resourceClosingExecutor = Executors.newCachedThreadPool();
private final Executor callbackExecutor = Executors.newCachedThreadPool();
private final Executor broadcastExecutor = Executors.newCachedThreadPool();
private final Executor mLifecycleExecutor = Executors.newSingleThreadExecutor(
        r -> new Thread(r, "odi-lifecycle-broadcast"));
```

### 51.10.5 Cancellation Pattern

All asynchronous AI APIs support cancellation through the same mechanism:

```mermaid
sequenceDiagram
    participant App
    participant SystemServer
    participant RemoteService

    App->>SystemServer: request(... cancelSignal)
    SystemServer->>RemoteService: execute(... cancelTransport)
    Note over SystemServer: cancelSignal.setRemote(cancelTransport)

    App->>App: cancellationSignal.cancel()
    App->>SystemServer: ICancellationSignal.cancel()
    SystemServer->>RemoteService: CancellationSignal fires
    RemoteService->>RemoteService: Stop processing
```

The `ICancellationSignal` transport crosses the Binder boundary so that
cancellation in the app process propagates to the remote service.

---

## 51.11 Evolution and Future Direction

### 51.11.1 Historical Timeline

```mermaid
gantt
    title AOSP AI Feature Timeline
    dateFormat  YYYY
    section Core ML
    NNAPI (8.1)                    :2017, 2026
    NpuManager (17, Chapter 53)    :2025, 2026
    section Intelligence
    TextClassifier (8.0)           :2017, 2026
    Content Capture (10)           :2019, 2026
    AppPrediction (10)             :2019, 2026
    section Privacy
    AdServices (13)                :2022, 2026
    OnDevicePersonalization (14)   :2023, 2026
    section Agents
    OnDeviceIntelligence (15)      :2024, 2026
    AppFunctions (16, matured 17)  :2024, 2026
    Computer Control (16)          :2025, 2026
```

The trend is clear: Android is evolving from passive intelligence (capturing
and classifying) toward active agent capabilities (executing functions,
controlling apps). Android 17 deepens the agent layer with runtime registration
and observation. Android 17 QPR2 hardens it with `AppInteractionManagerService`,
`SafetyEvaluatorManagerService`, async Computer Control, and AiSeal DMA
donation. At the same time, it retires the NNAPI HAL, AdServices on-device
execution, and the `PersonalContext` sample app. A dedicated NPU access
surface (NpuManager, Chapter 53) develops beside NNAPI.

### 51.11.2 The Agent Architecture Stack

Looking at all the pieces together, a modern AI agent on Android uses
multiple layers:

```mermaid
graph TB
    subgraph "Agent Intelligence"
        LLM["LLM / Generative Model<br/>(running on OnDeviceIntelligence)"]
    end

    subgraph "Agent Actions"
        AF["Structured Actions<br/>(AppFunctions)"]
        CC["UI Actions<br/>(Computer Control)"]
    end

    subgraph "Agent Perception"
        AS["Function Discovery<br/>(AppSearch)"]
        CCap["Context Understanding<br/>(Content Capture)"]
        TC["Text Understanding<br/>(TextClassifier)"]
        Screenshot["Visual Understanding<br/>(Computer Control screenshots)"]
    end

    subgraph "Agent Memory"
        AH["Interaction Logging<br/>(statsd attribution)"]
        AP["Usage Patterns<br/>(AppPrediction)"]
    end

    LLM --> AF
    LLM --> CC
    AS --> LLM
    CCap --> LLM
    TC --> LLM
    Screenshot --> LLM
    AH --> LLM
    AP --> LLM
```

**AppFunctions** is the "clean path" -- when apps expose structured functions,
the agent can invoke them directly with typed parameters and receive typed
responses.

**Computer Control** is the "universal fallback". When an app does not
expose AppFunctions, the agent can fall back to UI automation. It launches the
app on a virtual display. It controls the app through tap, swipe, and text
injection that screenshot analysis guides.

### 51.11.3 AppFunctions vs Computer Control: When to Use Each

| Criterion | AppFunctions | Computer Control |
|-----------|-------------|-----------------|
| **App cooperation required** | Yes (must implement service) | No |
| **Reliability** | High (typed contract) | Medium (UI can change) |
| **Speed** | Fast (direct RPC) | Slow (screenshot + analysis loop) |
| **Coverage** | Only participating apps | Any app with launcher activity |
| **Privacy** | Parameters visible to target app | Screenshots visible to agent |
| **User visibility** | Invisible to user | Can show mirror display |
| **Complexity** | Low (implement one method) | High (vision model needed) |
| **Error handling** | Typed error codes | Heuristic (check if UI changed) |

---

## 51.12 What Android 17 Changes in AppFunctions

The earlier sections already fold most of the Android 17 changes into the
running narrative. This section gathers the framework's 17-era maturation in one
place so the delta from the original Android 16 beta is explicit. Every claim
below is grounded in the framework source under
`frameworks/base/core/java/android/app/appfunctions/` and
`frameworks/base/services/appfunctions/`.

### 51.12.1 Runtime (Dynamic) Function Registration

In Android 16 a target app could only expose functions statically: declare an
`AppFunctionService` component and ship a metadata XML. Android 17 adds runtime
registration behind `FLAG_ENABLE_DYNAMIC_APP_FUNCTIONS`. An app implements the
`AppFunction` interface and registers it from an `Activity` or `Service`:

```java
// frameworks/base/core/java/android/app/appfunctions/AppFunction.java

public interface AppFunction {
    void onExecuteAppFunction(
            @NonNull ExecuteAppFunctionRequest request,
            @NonNull CancellationSignal cancellationSignal,
            @NonNull OutcomeReceiver<ExecuteAppFunctionResponse, AppFunctionException> callback);
}
```

```java
// frameworks/base/core/java/android/app/appfunctions/AppFunctionManager.java

AppFunctionRegistration registration =
        appFunctionManager.registerAppFunction(functionId, executor, appFunction);
// ... later, when the function should no longer be available:
registration.unregister();
```

The registration's lifetime is bounded by the registering `Context`. The
function is executable only while the registering process is unfrozen and the
`Context` is alive. The system holds a strong reference to the `AppFunction` and
logs a leak warning if the app forgets to `unregister()`.

The `functionIdentifier` must still match an entry in the app's
application-level `android.app.appfunctions` XML property. The metadata's
*scope* governs whether a function is global (`SCOPE_GLOBAL`) or tied to a
specific activity (`SCOPE_ACTIVITY`). Activity-scoped functions can only be
registered from an `Activity` context. Server-side, runtime registrations live
in `MultiUserDynamicAppFunctionRegistry`, keyed per user. The system server
invokes them through the `IAppFunctionExecutor` that the app passed at
registration. It does not bind a separate component.

### 51.12.2 Discovery, State, and Observation on AppFunctionManager

Android 17 moves discovery and state queries directly onto
`AppFunctionManager`. Typed APIs replace ad-hoc AppSearch queries. The flag
`FLAG_ENABLE_DYNAMIC_APP_FUNCTIONS` and the discovery/execution permissions
guard all of them:

| Method | Returns | Purpose |
|--------|---------|---------|
| `searchAppFunctions(spec, ...)` | `List<AppFunctionMetadata>` | Find functions matching an `AppFunctionSearchSpec` |
| `getAppFunctionStates(names, ...)` | `List<AppFunctionState>` | Runtime state (enabled, visibility) by `AppFunctionName` |
| `getAppFunctionActivityStates(ids, ...)` | `List<AppFunctionActivityState>` | Functions registered for given `AppFunctionActivityId`s |
| `observeAppFunctions(executor, observer)` | `AppFunctionObservation` | Watch for metadata/state changes |

An `AppFunctionName` is the (package, identifier) pair that uniquely names a
function. `observeAppFunctions` returns an `AppFunctionObservation` the caller
cancels when done; the `AppFunctionObserver` receives two callbacks:

```java
// frameworks/base/core/java/android/app/appfunctions/AppFunctionObserver.java

public interface AppFunctionObserver {
    void onAppFunctionMetadataChanged(@NonNull Set<String> changedPackageNames);
    void onAppFunctionStatesChanged(@NonNull Set<AppFunctionName> changedFunctionNames);
}
```

The intended flow is as follows. First, register an observer. Then call
`searchAppFunctions` / `getAppFunctionStates` to get the initial snapshot. After
that, re-query only the packages or function names that the observer reports as
changed. Server-side, this is driven by `AppFunctionMetadataObserver`. It fans
AppSearch change notifications out to both internal caches and client callbacks.

### 51.12.3 The Access-Management Framework

Android 17 turns ad-hoc allowlisting into a first-class access-management
surface with three execution and discovery permissions:

| Permission | Granted to | Effect |
|-----------|-----------|--------|
| `EXECUTE_APP_FUNCTIONS` | Allowlisted agents | Execute functions in allowlisted targets |
| `EXECUTE_APP_FUNCTIONS_SYSTEM` | Privileged system agents | Execute in any target; bypasses the allowlist |
| `DISCOVER_APP_FUNCTIONS` | Agents | Discover/observe functions without executing them |

On top of permissions, the framework tracks per (interactor, target)
**access flags** (51.2.4). In Android 17 QPR2, this access-control plane moved
from AppFunctions into the generalized App Interaction subsystem. The
permission subsystem's `AppInteractionAccessService`
(`frameworks/base/services/permission/java/com/android/server/permission/access/appinteraction/AppInteractionAccessService.kt`)
persists the flags, replacing the earlier `AppFunctionAccessService.kt`.
Privileged apps and system UI interact with it through `AppInteractionManager`
(`frameworks/base/core/java/android/app/AppInteractionManager.java`), guarded by
`MANAGE_APP_INTERACTION_ACCESS`:

- `getAccessFlags(...)` / `updateAccessFlags(...)` / `getAccessInfo(...)`
- `getInteractorPackageNames()` / `getInteractorAccessFlags(...)` / `getTargetAccessFlags(...)`
- `addAccessChangedListener(...)` / `removeAccessChangedListener(...)`
- `createSession(...)` to obtain an `AppInteractionSession` (and drive consent UI)

The management UI is reachable through activity actions on
`AppInteractionManager`
(`ACTION_MANAGE_APP_INTERACTION_ACCESS`, `ACTION_MANAGE_INTERACTOR_ACCESS`,
`ACTION_MANAGE_TARGET_ACCESS`, `ACTION_MANAGE_INTERACTOR_TARGET_ACCESS`, and
`@SystemApi` `ACTION_REQUEST_APP_INTERACTION_ACCESS`), gated by
`FLAG_APP_INTERACTION_ACCESS_CONTROL_ENABLED`. The signed agent allowlist is
served by `AllowlistManager` and read through `SystemAppFunctionAllowlistReader`
(51.2.16), replacing the Android 16 `DeviceConfig` + `Settings.Secure` model.

### 51.12.4 The App Interaction API

Android 17 factors interaction provenance out of AppFunctions into a shared
App Interaction API (`FLAG_ENABLE_APP_INTERACTION_API`). The attribution type
moved to `android.app.AppInteractionAttribution` (51.2.8).
`AppFunctionManagerService` publishes an `AppInteractionService` local service
when the flag is on. Android 17 QPR2 adds `AppInteractionManagerService`
(`SystemServer.java:1874-1878`, `Context.APP_INTERACTION_SERVICE = "app_interaction"`)
under `app_interaction_access_control_enabled`, unifying access control and
`AppInteractionSession` creation across AppFunctions and Computer Control
(51.12.7).

### 51.12.5 Multi-Service Functions and Request/Response Logging

Two further 17 changes loosen and instrument the execution path described in 51.2:

- **Multiple services per package.** The single-`AppFunctionService`-per-package model of 51.2
  is relaxed: a package may expose functions from several `AppFunctionService` components,
  indexed and executed together. `AppFunctionManagerServiceImpl` routes these unconditionally
  through `executeMultiServiceAppFunctionInternal(...)` (`AppFunctionManagerServiceImpl.java:603,721`).
  The earlier `enable_multi_service` and `enable_multi_service_bugfix` flags were removed in QPR2.
- **Persistent request/response logging.** On debuggable builds (`Build.isDebuggable()` at
  `AppFunctionManagerServiceImpl.java:1739`), `AppFunctionRequestResponseLogger` and
  `AppFunctionPersistentLogger` record execute requests and responses per user to
  `app_functions_request_response.log`, held in
  `AppFunctionManagerServiceImpl.mRequestResponseLoggerPerUser`.

### 51.12.6 The Allowlist Service and App-Interaction History

The access-management framework of 51.12.3 gained two supporting pieces, both new in 17:

- **A standalone `AllowlistService`.** 16 stored the agent allowlist in `DeviceConfig`
  / `Settings.Secure`. 17 adds a dedicated system service
  (`frameworks/base/services/allowlist/.../AllowlistService.java`). The service is published as
  `Context.ALLOWLIST_SERVICE`. `SystemServer` starts it only when `enableAppFunctionPermissionV2()`
  is set (`SystemServer.java:1704`). AppFunctions consumes it through an
  ArrayMap-cached `SystemAppFunctionAllowlistReader`, and shell tooling can
  inspect and override allowlist entries.
- **Interaction history as a queryable provider.** The App Interaction API (51.12.4) backs its
  history in a per-user SQLite database that is surfaced through a read-only ContentProvider
  (`AppInteractionHistoryProvider`, authority `com.android.appinteraction.history`). The
  `READ_APP_INTERACTION` permission guards the provider, and the default retention is 7 days. This generalizes and replaces
  16's appfunctions-local `AppFunctionAccessHistory*` classes. The user-facing side is an
  agent-activity timeline in PermissionController's `appinteraction` package
  (`ManageAccessActivity`, `InteractorListActivity`, `TargetAccessActivity`,
  `InteractorUsageDetailsFragment`, and `AppInteractionManagerCompat`).

Discovery itself also grew a typed metadata hierarchy in 17. It has `AbstractAppFunctionMetadata` with
`AppFunctionMetadata` / `AppFunctionPackageMetadata` / `AppFunctionSchemaMetadata`, plus the
qualified-name type `AppFunctionName`. `reader/AppFunctionMetadataReader` joins static
(manifest-declared) and runtime (dynamically registered, 51.12.1) sources into this hierarchy.

### 51.12.7 Android 17 QPR2: Safety Evaluation, Caller Restrictions, and Interaction Sessions

Android 17 QPR2 layers runtime safety evaluation, access-level restrictions, and
unified `AppInteractionSession` enforcement onto AppFunctions:

- **Pre-request and post-response safety evaluation.** `SafetyEvaluatorManagerService`
  (`frameworks/base/libs/safetyevaluator/services/com/android/server/safetyevaluator/SafetyEvaluatorManagerService.java:71`)
  starts at `SystemServer.java:1541-1545` (`Context.SAFETY_EVALUATOR_SERVICE`)
  only when an OEM overlays `R.string.config_defaultSafetyEvaluatorService`
  (with `RELEASE_SAFETY_EVALUATOR_EXTENSION`). When enabled and a request carries
  an `IAppInteractionSession`, `AppFunctionManagerServiceImpl` invokes
  `AppFunctionSafetyEvaluationHelper.evaluateExecuteAppFunctionRequest()`
  (`safety/AppFunctionSafetyEvaluationHelper.java:53-80`) before binding the
  target service, and `evaluateExecuteAppFunctionResponse()` (`:90-130`) through
  `SafeOneTimeExecuteAppFunctionCallback`'s `ResponseInterceptor` (`:1684-1689`).
  Both paths wrap `ExecuteAppFunctionRequestSafetyEvent` or
  `ExecuteAppFunctionResponseSafetyEvent` and delegate to
  `AppInteractionSessionServer.evaluateSafetyEvent()`.
- **`AppInteractionManagerService` and sessions.** `AppInteractionManagerService`
  (`frameworks/base/services/appinteraction/java/com/android/server/appinteraction/AppInteractionManagerService.java:63`,
  `SystemServer.java:1874-1878`) publishes `Context.APP_INTERACTION_SERVICE` and
  `AppInteractionManagerInternal`. Callers can bind an `AppInteractionSession`
  via `AppFunctionManager.executeAppFunction(AppInteractionSession, ...)`
  (`AppFunctionManager.java:236-256`). Access control checks run in
  `checkAppInteractionAccess()` (`AppFunctionManagerServiceImpl.java:621-669`).
- **Caller access levels and bugfix flags.** Under
  `enable_restricting_function_callers` (`flags.aconfig:78-83`), functions can
  declare `AppFunctionStaticMetadata.PROPERTY_ACCESS_LEVEL` (`self`, `system`,
  or `androidTrusted`). `AppFunctionMetadata.getAccessLevel()` maps these to
  `ACCESS_LEVEL_SELF` (`100`), `ACCESS_LEVEL_SYSTEM` (`200`), and
  `ACCESS_LEVEL_ANDROID_TRUSTED` (`300`), enforced by
  `CallerValidatorImpl.java:199-233`. Companion flags in `flags.aconfig` add
  caller-death cancellation for dynamic functions
  (`cancel_execution_on_caller_death` at `SafeOneTimeExecuteAppFunctionCallback.java:135`)
  and allowlist checks on state queries (`enable_allowlist_in_get_state_api`).

---

## 51.13 AiSeal: Sealed On-Device AI Compute

The intelligence subsystems covered so far run on the host OS, and the system
server mediates them. But the model weights, the inference code, and the
personal data they touch all live in ordinary Android processes. A sufficiently
privileged host component could observe these processes.

Android 17 introduces
**AiSeal**, a system service that closes that gap. It hosts on-device AI
payloads inside a *protected* virtual machine whose memory the host kernel
cannot read. AiSeal is the platform plumbing that lets an app reach an AI agent,
an inference engine, or a personal AppSearch database. The rest of the device is
sealed out of these.

Chapter 56 (Virtualization) covers the protected-VM machinery itself. This
machinery includes the Android Virtualization Framework (AVF), microdroid,
`VirtualizationService`, instance images, and protected-VM firmware
verification. This section covers only the AiSeal host service on top
of it and the connect flow an app uses to talk into the VM.

**Source tree (Android 17 QPR2):**

```
frameworks/base/core/java/android/aiseal/
    AiSealManager.java              -- @SystemApi host-side client (+ DMA donation)
    DonateMemoryBufferRequest.java  -- DMA-buf donation request builder (17 QPR2)
    DonatedMemoryBuffer.java        -- Handle for reclaiming donated memory (17 QPR2)
    AiSealException.java            -- Checked failure type
    IAiSealHostService.aidl         -- Host service: connectService + memory sharing
    aiseal.aconfig                  -- Flags aiseal_host_apis, aiseal_enable_ramdump,
                                       aiseal_memory_sharing_api
frameworks/base/services/aiseal/java/com/android/server/aiseal/
    AiSealSystemService.java        -- SystemService, publishes aiseal_system_internal
frameworks/native/services/aisealhostservice/
    src/main.rs                     -- Native Rust host service (creates and owns AVF VM)
    src/config.rs                   -- AiSeal config + protected_vm flag parsing
    src/memory.rs                   -- DMA-buf validation & GPA mapping (17 QPR2)
    src/payload.rs                  -- Payload (tenant APK) loading
    src/package_manager.rs          -- Calling-package resolution for ownership checks
    src/instance_data.rs            -- VM storage directory and image files
    src/vsock_selinux.rs            -- vsock connect with per-tenant SELinux MLS level
    aidl/com/android/internal/aiseal/
        IAiSealInternalService.aidl       -- Per-user lifecycle + trimMemory/pruneUsers
        IAiSealSystemInternalService.aidl -- Reverse registration from host to system_server
    aisealhostservice.rc            -- init service definition
```

### 51.13.1 What AiSeal Is

AiSeal hosts a single protected virtual machine that runs several AI-related
payloads behind a sealed boundary. `AiSealManager`'s own documentation describes
three tenants of the VM. The first is an AppSearch database for personal data
that should *not* be accessible from the host OS. The second is an on-device AI
inference service that processes that data with large models. The third is a set
of AI agents that resolve user requests using it
(`frameworks/base/core/java/android/aiseal/AiSealManager.java`).

In other words, AiSeal is confidential on-device compute. It is where Android 17
can run an assistant's reasoning over a user's private data. The guarantee is
hardware-enforced: the host platform cannot inspect the computation.

Two terms recur. A **tenant** is a package whose code and configuration are
loaded into the VM as a payload. An **exported service** is a vsock endpoint
that a tenant publishes inside the VM (via `AVmPayload_runVsockRpcServer`). The
tenant also names it in the AiSeal configuration file. The matching *host*
application, which is the package that owns the tenant, reaches that service
from outside the VM through `AiSealManager.connectService(name)`.

AiSeal is gated three ways. It is a `@SystemApi` guarded by the flag
`android.aiseal.aiseal_host_apis` (`aiseal.aconfig`); it requires the system
feature `PackageManager.FEATURE_AISEAL` (`"android.software.aiseal"`); and the
device property `service.aiseal.enable` must be set. `AiSealManager.isEnabled()`
checks the feature and the property together before any connection is attempted.
The VM does not model Android's profile separation. So `AiSealManager` is
documented as accessible only by the primary user. Secondary-user requests must
be routed through the primary user.

### 51.13.2 The Connect Flow

A host application connects to a sealed service through one method,
`AiSealManager.connectService(String name)`, which is annotated `@WorkerThread`
(it may block) and requires `android.permission.MANAGE_AISEAL_VIRTUAL_MACHINE`.
The request crosses two boundaries. The first is from the app into the
system-published `aiseal_host` binder. The host-side native `aisealhostservice`
serves this binder. The service then opens a vsock connection into the VM, to
the tenant's own vsock service.

In Android 17 QPR2, `AiSealSystemService` publishes `"aiseal_system_internal"`
(`IAiSealSystemInternalService`) in `system_server`. `aisealhostservice` then
registers its `IAiSealInternalService` callback back with `system_server`
(`main.rs:287-297`) instead of publishing `"aiseal_internal"` in ServiceManager.
The following diagram shows the connect path and lifecycle registration.

```mermaid
graph TB
    subgraph host["Host OS"]
        APP["Host App<br/>(tenant owner)"]
        ASM["AiSealManager<br/>(@SystemApi, connectService name)"]
        SS["AiSealSystemService<br/>(system_server, aiseal_system_internal)"]
        SM["ServiceManager<br/>(aiseal_host / aiseal_system_internal)"]
        HOST["aisealhostservice<br/>(Rust, IAiSealHostService)"]
    end

    subgraph avf["AVF (see Chapter 56)"]
        VS["VirtualizationService"]
    end

    subgraph vm["Protected VM (microdroid)"]
        TEN["Tenant vsock service<br/>(exported by name)"]
        GA["Guest agent<br/>(unlocks CE storage)"]
        TEN ~~~ GA
    end

    APP --> ASM
    ASM -->|"connectService(name) via aiseal_host binder"| HOST
    HOST -->|"vsock connect to tenant port"| TEN
    HOST -. "ParcelFileDescriptor (vsock fd)" .-> ASM
    HOST -->|"registerAiSealInternalService()"| SS
    SS -->|"per-user lifecycle over IAiSealInternalService"| HOST
    HOST --> GA
    VS -->|"hosts / verifies"| vm
    HOST -. "add_service" .-> SM
    SS -. "publishService()" .-> SM
```

Inside `connectService`, `AiSealManager` resolves the `aiseal_host` binder
(`Context.AISEAL_HOST_SERVICE == "aiseal_host"`, via
`ServiceManager.waitForService`) and calls its AIDL method
`IAiSealHostService.connectService(name)`, which returns a
`ParcelFileDescriptor` wrapping the vsock connection. The manager wraps the call
in `VirtualMachine.binderFromPreconnectedClient(...)` so the returned descriptor
is adopted as an RPC-binder client to the in-VM service.

On the receiving side, the host-side native service
(`frameworks/native/services/aisealhostservice/src/main.rs`)
implements `connectService` in four steps. First, it enforces
`MANAGE_AISEAL_VIRTUAL_MACHINE`. Second, it looks the requested name up in the
service-to-owner map that is built from the AiSeal config. Third, it checks that
the calling package *owns* that tenant (system\_server and root may call any
service). Finally, it opens a vsock connection to the tenant's declared port
with a derived SELinux context.

The ownership check is the key isolation
property. A host app can connect only to services exported by the tenant it
owns, never to another tenant's.

Init launches the native service only when sealing is on. The
`aisealhostservice.rc` file declares the service `disabled` and enables it on
`property:sys.boot_completed=1 && property:service.aiseal.enable=1`. It stops the
service again if `service.aiseal.enable` goes to `0`.

At startup `main.rs` reads `service.aiseal.enable`. It waits for boot
completion, connects to `VirtualizationService`, and loads the tenant payload
(plus `/vendor/etc/avf/microdroid/microdroid_vendor.img` when present at
`main.rs:180-192`). It starts the VM with optional ramdump when
`aiseal_enable_ramdump` and `debuggable` are set (`main.rs:199`). Next,
`main.rs` registers `aiseal_host` (`:284`), connects to `"aiseal_system_internal"`
(`:287-289`), links to `system_server` death (`:290-294`), and calls
`registerAiSealInternalService(&internal_service)` (`:295-297`).

### 51.13.3 Per-User CE-Key (kekFile) Handling

AiSeal stores per-user personal data in an encrypted database inside the VM.
That storage must be locked and unlocked in lockstep with Android's
credential-encrypted (CE) storage on the host. The bridge is
`AiSealSystemService`
(`frameworks/base/services/aiseal/java/com/android/server/aiseal/AiSealSystemService.java`),
a `SystemService` registered in `SystemServer.java:3085-3087` (guarded by both
`PackageManager.FEATURE_AISEAL` and `android.aiseal.Flags.aisealHostApis()`).
It publishes `"aiseal_system_internal"` (`IAiSealSystemInternalService`,
`AiSealSystemService.java:59,76-95`), receives the `IAiSealInternalService`
binder callback from `aisealhostservice`, and forwards user-lifecycle events
plus memory-pressure `trimMemory()` (`ComponentCallbacks2` at `:321-341`):

| Host callback | Forwarded call | In-VM effect |
|---------------|----------------|--------------|
| `onUserUnlocking(user)` | `onUserUnlocking(userId, kekFile)` | Guest agent unlocks that user's CE storage in the VM |
| `onUserStopped(user)` | `onUserStopped(userId)` | Guest agent locks that user's CE storage |
| `onUserRemoved (broadcast)` | `onUserRemoved(userId)` | Guest agent destroys that user's CE storage |
| `onTrimMemory(level)` / `onLowMemory()` | `trimMemory()` | Guest agent runs `trimAsync()` |

The unlocking path is where the key-encryption key (KEK) crosses the boundary.
On `onUserUnlocking`, `AiSealSystemService` computes a per-user file path under
the host's CE system directory with `Environment.buildPath(getDataSystemCeDirectory(userId), "AiSeal", "kek")`.
Then it creates the directory and runs `SELinux.restorecon` on it. Last, it
passes the *path* (not the key bytes) to the VM via
`IAiSealInternalService.onUserUnlocking(userId, kekFilePath)`.

The host-side `aisealhostservice`'s internal service wraps that path in an
`ICEStoreKEK` binder. It hands the binder to the in-VM guest agent's
`userUnlocked(userId, kek)`. The guest agent calls back through
`ICEStoreKEK.getKEK()` to read the key from the (host-side, CE-protected) file.
To write a freshly generated key back, it calls `onKEKCreated(key)`.

The KEK file lives under the user's CE directory. So it is only readable while
that user is unlocked on the host. The VM's per-user encrypted storage is
therefore cryptographically tied to the same lock state as the rest of the
user's data. If `aisealhostservice` has not yet registered via
`aiseal_system_internal` (`IAiSealSystemInternalService.registerAiSealInternalService`)
when a user unlocks, the service records the user in `mUnlockedUsers`. It
replays the unlock once registration completes.

### 51.13.4 Protected VM vs Nonprotected Fallback

Whether the AiSeal VM is a *protected* VM is governed by the device property
`service.aiseal.protected_vm`, read in `config.rs`
(`AISEAL_PROTECTED_VM_FLAG`). The default is `true`: a protected VM whose guest
memory is inaccessible to the host kernel and hypervisor, which is the entire
point of "sealing." Setting the property to `false` requests a *nonprotected*
VM -- the same payload and the same connect flow, but without the
memory-confidentiality guarantee. The flag is plumbed straight through to AVF as
the `protectedVm` field of `VirtualMachineAppConfig` when `main.rs` starts the
VM. The nonprotected mode exists chiefly for development and for devices whose
hardware lacks protected-VM support; production sealing relies on the protected
default.

Chapter 56 covers the deeper question of how a protected VM actually keeps its
memory private from the host. This includes pKVM, stage-2 page protection, and
protected-VM firmware attestation.

### 51.13.5 DMA Memory Buffer Donation (Android 17 QPR2)

Android 17 QPR2 adds zero-copy DMA buffer sharing into the AiSeal VM behind
`android.aiseal.aiseal_memory_sharing_api` (`aiseal.aconfig:18-23`):

- **Client donation API.** `AiSealManager` (`AiSealManager.java:146-227`) adds
  `isMemoryDonationSupported()`, `donateMemoryBuffer(DonateMemoryBufferRequest)`,
  and `relinquishMemoryBuffer(DonatedMemoryBuffer)`, all guarded by
  `MANAGE_AISEAL_VIRTUAL_MACHINE`. `DonateMemoryBufferRequest.Builder` pairs a
  client key string with a DMA buffer `ParcelFileDescriptor`
  (`DonateMemoryBufferRequest.java:55-94`). Once donated, the host cannot read
  or modify the buffer until `relinquishMemoryBuffer()` returns it.
- **Native `MemoryManager` enforcement.** In `aisealhostservice`,
  `memory::MemoryManager` (`frameworks/native/services/aisealhostservice/src/memory.rs:157-200`)
  verifies hypervisor support with
  `hypervisor_props::is_dynamic_zero_copy_memshare_supported()`. It also checks
  that the descriptor is a real `dma_buf` via `DMA_BUF_IOCTL_SYNC`. Last, it
  calls `VmInstance::add_memory_mapping()` or `remove_memory_mapping()`
  (`memory.rs:96-122`) to map or unmap the buffer in guest physical address
  space.

## 51.14 PersonalContext: On-Device Personal Context in the PCC

> **Android 17 QPR2 status: active `system_server` service; reference app emptied.**
> In Android 17 QPR2, the privileged reference app under
> `packages/apps/PersonalContext/` was emptied (only `OWNERS` remains). However,
> the platform personal-context framework under
> `frameworks/base/core/java/android/service/personalcontext/`,
> `android.app.personalcontext`, and `PersonalContextManagerService` in
> `system_server` remain active and receive major QPR2 surface, allowlisting,
> public-API, and attribution updates.

Where AiSeal seals AI compute inside a VM, **PersonalContext** coordinates
on-device contextual hints, understanders, and insight rendering inside
Android's *Private Compute Core* (PCC) model. It connects passive capture
sources (such as Content Capture and notifications) with platform-authorized
understanders and surface-specific renderers.

### 51.14.1 PersonalContextManagerService in `system_server`

`SystemServer` starts `PersonalContextManagerService` when
`R.bool.config_enablePersonalContextManagerService` is enabled
(`frameworks/base/services/java/com/android/server/SystemServer.java:2720-2722`):

- **Dual binder publication and internal service.**
  `PersonalContextManagerService`
  (`frameworks/base/services/core/java/com/android/server/personalcontext/PersonalContextManagerService.java:165,487-497,3010`)
  extends `SystemService` and implements `AccessController.EventListener`. In
  `onStart()`, it publishes `Context.PERSONAL_CONTEXT_SERVICE` (`BinderService`
  implementing `frameworks/base/core/java/android/service/personalcontext/IPersonalContextManager.aidl`)
  and, when `Flags.publicApis()` is enabled, `Context.APP_PERSONAL_CONTEXT_SERVICE`
  (`AppBinderService` implementing
  `frameworks/base/core/java/android/app/personalcontext/IPersonalContextManager.aidl`).
  Its `LocalService` (`:3010`) publishes `PersonalContextManagerInternal` for
  in-process callers such as `ContentCaptureProcessingService`.
- **App-facing adapter (`AppBinderService`).**
  `frameworks/base/services/core/java/com/android/server/personalcontext/AppBinderService.java:55-119`
  handles `Context.APP_PERSONAL_CONTEXT_SERVICE` calls, enforcing permissions
  such as `CHANGE_PERSONAL_CONTEXT_MODE` and translating app-layer metadata,
  events, and insights via `InsightConversionUtils.toService()` before
  forwarding to `BinderProxy`.
- **Allowlist resolution (`UnderstanderAllowlistManager`).**
  `frameworks/base/services/core/java/com/android/server/personalcontext/UnderstanderAllowlistManager.java`
  resolves eligible agent understanders per user by querying
  `AllowlistManager.ALLOWLIST_ID_PERSONAL_CONTEXT_AGENT_UNDERSTANDERS` (when
  `allow_understander_registration` is enabled), falling back to `DeviceConfig`
  (`KEY_AGENT_UNDERSTANDER_ALLOWLIST`) and
  `R.array.config_allowlistPersonalContextAgentUnderstanders`.

### 51.14.2 Surface Workflows, Attribution, and QPR2 Flags

Under QPR2's `surface_based_workflows` refactor, `PersonalContextManagerService`
routes hints and rendered insights across typed destination surfaces and adds a
dedicated provenance service:

- **Typed destination surfaces.**
  `frameworks/base/services/core/java/com/android/server/personalcontext/ScreenWhisperSurface.java`
  binds an `ActivityTaskInfo` to `ScreenWhisperDestinationSpec`.
  `frameworks/base/services/core/java/com/android/server/personalcontext/RemoteAutofillSurface.java`
  pairs an `AutofillId` and `ActivityTaskInfo` with
  `RemoteAutofillDestinationSpec` for floating suggestions.
- **Embedded visualizer rendering.**
  `frameworks/base/services/core/java/com/android/server/personalcontext/embedded/SurfaceEmbeddedInsightRenderer.java`
  manages `InsightSurfaceClientInfo` registrations, binds `IVisualizerViewHost`,
  and forwards hints directly to active visualizer sessions instead of falling
  back to full workflow discovery.
- **PCC-confined attribution (`AttributionHandlerService`).**
  `frameworks/base/core/java/android/service/personalcontext/attribution/AttributionHandlerService.java:71-73`
  is a `@SystemApi` `@FlaggedApi(Flags.FLAG_ENABLE_PERSONAL_CONTEXT_ATTRIBUTION_SUPPORT)`
  abstract `Service` for displaying insight data provenance. Subclasses must
  run inside the PCC sandbox or a PCC-trusted component and declare
  `BIND_CONTEXT_COMPONENT_SERVICE` alongside `PERSONAL_CONTEXT_HANDLE_ATTRIBUTION`.
- **`cp3a` and `cp4a` `android.service.personalcontext` flags.**
  In `frameworks/base/core/java/android/service/personalcontext/flags.aconfig`,
  `cp3a` enables (`READ_ONLY`) `enforce_personal_context_pcc_access_control`,
  `enforce_personal_context_role_access_control`, `allow_null_autofill_value_in_hint`,
  `debounce_component_service_unbind`, `force_stop_client_unbind`,
  `service_client_cleanup`, and `use_shared_package_monitor_in_embedded_renderer`.
  `cp4a` enables (`READ_ONLY`) `public_apis`, `surface_based_workflows`,
  `allow_understander_registration`, `enable_egress_validation_for_understander`,
  `enable_personal_context_app_functions_support`,
  `enable_augmented_autofill_destination`, `enable_top_level_setting`,
  `hint_serialization_by_parcel`, `insight_serialization_by_parcel`,
  `per_app_setting_resource_default`, `restrict_legacy_understander_api`,
  `service_executor`, `unbind_on_unregister`, and `client_memory_leak_fix`.

### 51.14.3 Historical Reference App (`packages/apps/PersonalContext` in Android 17 r1)

In Android 17 r1, `packages/apps/PersonalContext/` (package
`com.android.personalcontext`) shipped as the privileged reference client
implementing `ContextUnderstanderService` before its sources were removed in
QPR2. It registered three `ContextUnderstanderService` subclasses
(`ChatUnderstanderService`, `NotificationUnderstanderService`, and
`ContextMenuUnderstanderService`), each protected by
`BIND_CONTEXT_COMPONENT_SERVICE`:

| Service | Hint it consumed |
|---------|------------------|
| `ChatUnderstanderService` | Conversation hints (chat content captured from messaging UIs) |
| `NotificationUnderstanderService` | Posted-notification hints |
| `ContextMenuUnderstanderService` | Context-menu / selection hints |

Each understander overrode `onInitializeFilter()` to declare hint filters (such
as `ContentCaptureConversationHint`) and `onUnderstand(hints)` to emit
`ContextInsight` objects. In Android 17 r1, the deleted app was gated by
`enable_osi` alongside the platform's `enable_personal_context_service` flag.

Every component of the r1 reference app carried
`android:privateComputeCore="@bool/enable_personal_context_pcc"` in its manifest.
This attribute placed the app in the PCC sandbox (`attrs_manifest.xml`), denying
general network egress so data left only through audited PCC egress APIs. Its
signature-level (`signature|privileged`, with `PERSONAL_CONTEXT_READ_SETTINGS`
also `recents`) permissions carry `allowedInPrivateComputeCore`
(`frameworks/base/core/res/AndroidManifest.xml`):

| Permission | Role |
|-----------|------|
| `PERSONAL_CONTEXT_RECEIVE_HINTS` | Receive hints delivered to understander/refiner services |
| `PERSONAL_CONTEXT_PUBLISH_INSIGHTS` | Publish the insights an understander produces |
| `PERSONAL_CONTEXT_READ_SETTINGS` | Read personal-context settings |
| `USE_ON_DEVICE_INTELLIGENCE` | Drive the on-device inference path (see 51.4) |

In Android 17 r1, PersonalContext acted as a *consumer* of OnDeviceIntelligence
(51.4) to summarize and rank recalls. It also stored derived `GenericDocument`s
in AppSearch via `MemoryIndexManager` and `MemorySearchAgent` (both removed in
QPR2). The following diagram shows that Android 17 r1 reference-app pipeline:

```mermaid
graph LR
    subgraph sources["Passive sources (51.7)"]
        CC["Content Capture<br/>(conversations)"]
        NOTIF["Notifications"]
    end

    subgraph pcc["PersonalContext (PCC sandbox)"]
        US["ContextUnderstanderService<br/>(Chat / Notification / ContextMenu)"]
        ODI["OnDeviceIntelligence<br/>(USE_ON_DEVICE_INTELLIGENCE, 51.4)"]
        MIM["MemoryIndexManager"]
        MSA["MemorySearchAgent<br/>(keyword + semantic)"]
        STORE["AppSearch memory store"]
    end

    CONS["Assistant / intelligence<br/>feature (ContextInsight)"]

    CC -->|"hints"| US
    NOTIF -->|"hints"| US
    US -->|"summarize / rank"| ODI
    ODI --> MIM
    MIM -->|"GenericDocument"| STORE
    STORE --> MSA
    MSA -->|"recalls / actions"| US
    US -->|"publish insights"| CONS
```

### 51.14.4 Privacy Posture

PersonalContext's platform privacy posture rests on the PCC model enforced by
`PersonalContextManagerService` and `PccSandboxManagerService` (51.16):

1. **Sandbox confinement.** Understander components and `AttributionHandlerService`
   run in `privateComputeCore` or PCC-trusted processes (`enforce_personal_context_pcc_access_control`),
   preventing arbitrary network egress and routing outbound assistant queries
   through PCC egress validation.
2. **Role and allowlist gating.** `UnderstanderAllowlistManager` and
   `AccessController` verify caller roles (`enforce_personal_context_role_access_control`),
   `AllowlistManager` membership, and `signature|privileged` permissions flagged
   with `allowedInPrivateComputeCore`.
3. **User and per-app controls.** `enable_top_level_setting` and
   `per_app_setting_resource_default` give users global and per-package switches
   over which apps supply personal-context hints.

## 51.15 ContentSafety: On-Device Content-Safety Inference

Android 17 adds **ContentSafety**, a new platform service. A privileged caller uses it to ask
an OEM-provided, on-device model whether a piece of content is sensitive or unsafe. The
content never leaves the device. It is the safety-layer sibling of OnDeviceIntelligence
(51.4): same "broker + sandboxed inference" shape, but purpose-built for content classification
rather than general generative inference. The whole feature is gated by the `enable_contentsafety`
flag (`frameworks/base/core/java/android/app/contentsafety/flags/contentsafety.aconfig`,
namespace `ondevicesafety`) and only starts when an OEM ships an implementation.

### 51.15.1 The Client API

`ContentSafetyManager`
(`frameworks/base/core/java/android/app/contentsafety/ContentSafetyManager.java`) is the
`@SystemService(Context.CONTENT_SAFETY_SERVICE)` entry point, annotated
`@FlaggedApi(FLAG_ENABLE_CONTENTSAFETY)`. A caller holding `CHECK_CONTENT_SAFETY`
submits a `requestCheckContent(...)` call. In Android 17 QPR2, `content_safety_api_v2`
(`contentsafety.aconfig:13`) adds a `List<ClassifiableContent>` overload
(`ContentSafetyManager.java:397`) returning `ContentClassificationResult`s via
`CheckContentCallback`, deprecating the older `Map`-based overload (`:320,343`).
On the legacy path, success codes include `CONTENT_SAFETY_SUCCESS_NONE` and
`CONTENT_SAFETY_SUCCESS_SENSITIVE` (`:213,218`). A companion
`requestIsFeatureEnabled(...)` (`:497`) lets callers probe feature availability.
Separately, `content_restriction_api` (`contentsafety.aconfig:21`) pairs
`ContentRestrictionService` (`SystemServer.java:3196`) with
`ContentSafetyAppService` (`frameworks/base/core/java/android/service/contentsafety/ContentSafetyAppService.java`).

### 51.15.2 The Broker and the Sandbox

The work is split across two OEM-implemented services, exactly mirroring the dual-service
isolation of 51.4.4:

- **`ContentSafetyService`** (`frameworks/base/core/java/android/service/contentsafety/ContentSafetyService.java`)
  is the *privileged* broker, bound by the system with `BIND_CONTENT_SAFETY_SERVICE`. It does no
  inference itself. It manages sandboxed and settings service lifecycles
  (`onNotifySandboxedServiceConnected/Disconnected`, `onNotifySettingsServiceConnected/Disconnected`,
  lines 259-272) and supplies feature data (`onGetFeatureRequest`, line 235).
  Under `content_safety_api_v2`, it also reports supported MIME types
  (`onGetSupportedMimeTypes()`, line 245) and cancels active scans
  (`onCancelClassification()`, line 251).
- **`ContentSafetySandboxedService`** (`.../service/contentsafety/ContentSafetySandboxedService.java`)
  is the *isolated* inference process, bound with `BIND_SANDBOXED_CONTENT_SAFETY_SERVICE`.
  Under `content_safety_api_v2`, `onRequestClassification(List<ClassifiableContent>, CheckContentCallback)`
  (line 278) replaces the deprecated `onCheckContentRequest(...)` hook (line 264), while
  `onLoadFeatureRequest(...)` loads a model/feature. An isolated sandbox keeps the
  model away from the privileged broker's process, matching the ODI sandboxed
  inference service.

A third `ContentSafetySettingsService` carries configuration. On the framework side,
`ContentSafetyManagerService`
(`frameworks/base/services/core/java/com/android/server/contentsafety/ContentSafetyManagerService.java`)
is the `SystemService` that publishes the manager and *orchestrates* each check.
It fetches feature/model data from the broker and forwards classification calls
to the sandboxed service itself. The privileged broker never invokes the sandbox
directly.

`SystemServer` starts this service only when an OEM has
defined the implementation and the flag is on. The start method is `startContentSafetyManagerService`
(`SystemServer.java:2152`/`3721`). Otherwise, this method logs "ContentSafetyManagerService not
defined by OEM or disabled by flag". The caller permission `CHECK_CONTENT_SAFETY` and the two bind
permissions `BIND_CONTENT_SAFETY_SERVICE` / `BIND_SANDBOXED_CONTENT_SAFETY_SERVICE` are declared
in `core/res/AndroidManifest.xml` (lines 10060, 10069, 10079).

```mermaid
graph TD
    APP["Caller: ContentSafetyManager.requestCheckContent()<br/>(holds CHECK_CONTENT_SAFETY)"] --> MS["ContentSafetyManagerService<br/>(system_server, orchestrates)"]
    MS -->|"requestGetFeature"| SVC["ContentSafetyService<br/>(privileged broker, BIND_CONTENT_SAFETY_SERVICE)"]
    SVC -->|"feature/model files"| MS
    MS -->|"requestCheckContent"| SAND["ContentSafetySandboxedService<br/>(isolated, BIND_SANDBOXED_CONTENT_SAFETY_SERVICE)"]
    SAND -->|"result"| RES["Result: SUCCESS_NONE or SUCCESS_SENSITIVE"]
    RES --> APP
    style SAND fill:#9C27B0,color:#fff
    style RES fill:#4CAF50,color:#fff
```

In the agentic landscape this is the on-device guardrail. An assistant or AppFunctions agent can
consult it before it surfaces or acts on generated/processed content. The classification model
is sandboxed, and the content never leaves the device.

## 51.16 Private Compute Core (PCC) Framework v2

Android 17 QPR2 upgrades the **Private Compute Core** (PCC) sandbox infrastructure
into a full v2 platform framework. It spans audited SQLite storage, screened
assistant egress, non-PCC data migration, and crash-backoff service recovery.

### 51.16.1 `PccSandboxManagerService` and `PccSandboxManagerServiceImpl`

`SystemServer` unconditionally starts `PccSandboxManagerService` during
`startOtherServices()` (`frameworks/base/services/java/com/android/server/SystemServer.java:1886-1887`):

- **Lifecycle and wiring (`PccSandboxManagerService`).**
  `frameworks/base/services/core/java/com/android/server/privatecompute/PccSandboxManagerService.java:30-100`
  initializes `PccEgressDatabaseHelper`, `EgressValidationHelper`, and
  `EgressReminderHandler` when `Flags.enablePccAssistantEgress()` is enabled.
  `onStart()` publishes `Context.PCC_SANDBOX_SERVICE` (`mServiceImpl`), native
  binder `pcc_sandbox_native`, and `PccSandboxManagerInternal`. `onBootPhase()`,
  `onUserUnlocking()`, `onUserStopped()`, and `onUserUnlocked()` drive egress
  cleanup jobs, reminder receivers, and per-user audit databases.
- **Core binder implementation (`PccSandboxManagerServiceImpl`).**
  `frameworks/base/services/core/java/com/android/server/privatecompute/PccSandboxManagerServiceImpl.java`
  implements `IPccSandboxManager.Stub`. It enforces a 10 KB query payload cap
  (`MAX_EGRESS_QUERY_SIZE_BYTES`) and tracks up to 1,000 consumed session IDs
  per user. It also schedules 12-hour audit log cleanup jobs and exposes
  `cmd pcc_sandbox` shell diagnostics.

### 51.16.2 SQLite Auditability v2 (`AuditLogDatabaseManager` and `AuditLogDataEntry`)

Under `enable_pcc_auditability_updates`, PCC audit logging moves from flat files
to per-user SQLite databases with three user-facing states (`STATUS_OFF`,
`STATUS_LIMITED`, and `STATUS_ALL` on `PccSandboxManager`):

- **Lazy per-user manager (`AuditLogDatabaseManager`).**
  `frameworks/base/services/core/java/com/android/server/privatecompute/AuditLogDatabaseManager.java:51-98`
  lazily creates one `UserDatabaseHandler` per user under CE storage
  (`Environment.getDataMiscCeDirectory(userId)`). Each handler serializes writes
  on a single-thread executor and enforces a 10 MB default cap
  (`PccProperties.audit_mode_log_file_max_size_kb()`).
- **Eviction and retention (`SqliteAuditLogDatabase`).**
  `frameworks/base/services/core/java/com/android/server/privatecompute/SqliteAuditLogDatabase.java`
  checks size every 10 inserts and evicts the oldest 10% of rows when full
  (`DB_EVICTION_PERCENTAGE = 0.10`). It retains `STATUS_ALL` entries for 12
  hours (`RETENTION_MODE_ALL_MILLIS`) and limited entries for 72 hours
  (`RETENTION_MODE_LIMITED_MILLIS`).
- **Dashboard parcelable (`AuditLogDataEntry.aidl`).**
  `frameworks/base/core/java/android/app/privatecompute/AuditLogDataEntry.aidl`
  and `AuditLogDataEntry.java` define the `@SystemApi` record returned to the
  Settings dashboard via `AuditLogDataQuery` pagination tokens. Entries cover
  binder transactions, PCC gateway network calls, and proactive assistance
  queries.

### 51.16.3 Assistant Egress Validation, Rate Limiting, Content Screening, and Data Migration

Under `enable_pcc_assistant_egress`, PCC sandbox components send assistant queries
outside the sandbox through a multi-stage validation pipeline:

- **Hint session validation (`AssistantQueryEgressValidationProcessor`).**
  `frameworks/base/services/core/java/com/android/server/privatecompute/AssistantQueryEgressValidationProcessor.java`
  tracks up to 100 active `userId:sessionId` sessions (`ACTIVE_SESSION_LIMIT`).
  It keeps at most 500 hints in memory (`IN_MEMORY_HINT_LIMIT`) before flushing
  payloads to `EgressValidationDatabase` while preserving fast validation counts.
- **Per-package rate limiting (`AssistantQueryEgressRateLimiter`).**
  `frameworks/base/services/core/java/com/android/server/privatecompute/AssistantQueryEgressRateLimiter.java`
  maintains a 100-entry LRU cache of 24-hour rolling windows keyed by
  `userId/packageName`. Each window caps usage at 200 attempts and 100 successes
  (plus a 10-slot in-flight buffer).
- **Fail-closed content screening (`ContentProtectionHandler`).**
  `frameworks/base/services/core/java/com/android/server/privatecompute/ContentProtectionHandler.java`
  downloads and runs OnDeviceIntelligence `ContentProtectionModel` with a
  1,000 ms timeout (`SCAN_CONTENT_TIMEOUT_MS`) and a 3-hour check cooldown.
  Under `enable_intent_classification`, `PccSandboxManagerServiceImpl` fails
  closed and rejects egress if screening times out, throws, or flags sensitive
  content.
- **Proxy delivery and reminders (`EgressReceiverService` and `EgressReminderHandler`).**
  `frameworks/base/core/java/android/app/privatecompute/EgressReceiverService.java:47-96`
  and `frameworks/base/core/java/android/app/privatecompute/IEgressReceiver.aidl`
  define the partner agent proxy service (bound with `BIND_PCC_EGRESS_SERVICE`)
  that receives `AssistantQueryRequest` calls in `onQueryReceived()`.
  `frameworks/base/services/core/java/com/android/server/privatecompute/EgressReminderHandler.java`
  schedules user reminder notifications on a 180-day interval
  (`REMINDER_INTERVAL_MILLIS`).
- **Non-PCC data migration (`DataMigrationToPccService`).**
  `frameworks/base/core/java/android/app/privatecompute/DataMigrationToPccService.java`
  (action `android.app.privatecompute.DataMigrationToPccService`, permission
  `BIND_DATA_MIGRATION_FOR_PRIVATECOMPUTE`, `MIGRATION_TIMEOUT_MS = 60_000`) lets
  non-PCC components migrate state into PCC storage. `PccSandboxManagerServiceImpl`
  verifies that the bound service is not marked as a PCC component and sanitizes
  returned extras through `PccBundleSanitizationUtil`.
- **Privileged file migration (`FileService` and `InstalldProcessor`).**
    Under `frameworks/base/services/files/`, `FileService`
    (`frameworks/base/services/files/java/com/android/server/files/FileService.java:54,108-119`)
    publishes `Context.FILE_SERVICE` and registers `InstalldProcessor`
    (`frameworks/base/services/files/java/com/android/server/files/InstalldProcessor.java:53-68,125-232`).
    `InstalldProcessor` handles `(AppDataFileSource, PccTarget)` pairs for
    `OPERATION_MOVE` and `OPERATION_COPY`. It verifies
    `Process.isPrivateComputeCoreUid(aInfo.pccUid)`, dispatches
    `Installer.moveAppDataPath()` or `Installer.copyAppDataPath()` to `installd`,
    and emits `PrivateComputeStatsLogUtil.logPccDataMigrationStateChanged()`
    telemetry alongside `DataMigrationToPccService` (see Chapter 34, Section 34.27.6).

### 51.16.4 PCC Framework v2 Flags (`cp4a`)

All six core v2 flags in
`frameworks/base/core/java/android/app/privatecompute/flags/flags.aconfig` ship
enabled (`READ_ONLY`) in `cp4a`:

| Flag | Purpose |
|------|---------|
| `enable_pcc_framework_support_v2` | Enables v2 PCC framework checks, per-package `trusted-instrumented-clients`, and `BlobMetadata` gating |
| `enable_pcc_assistant_egress` | Enables audited assistant egress validation, rate limiting, `EgressReceiverService`, and `EgressReminderHandler` |
| `enable_pcc_auditability_updates` | Enables SQLite-backed `AuditLogDatabaseManager`, three audit states, `AuditLogDataEntry`, and user lifecycle hooks |
| `implement_backoff_on_pcc_service_crash_v2` | Defers unbinding crashed PCC services (`TextClassificationManagerService`, `RemoteSearchUiService`, `RemoteContentSuggestionsService`, `HotwordDetectionConnection`) with backoff |
| `pcc_caller_checks_changes` | Exposes `Process.areUidsForSameApplication()`, `getAppUidForPrivateComputeCoreUid()`, `getPrivateComputeCoreUidForAppUid()`, and `ApplicationInfo.pccUid` |
| `pcc_permission_changes_v2` | Enables `usesPermissionFlags="privateComputeCoreOnly"` enforcement in `PermissionPolicy`, `PermissionService`, `AppOpsService`, and `PackageInfoUtils` |

---

## 51.17 Voice Interaction and Hotword / VisualQuery Sandboxes

Always-on assistant triggers sit at the boundary between low-power audio DSPs
and untrusted assistant logic. Under `frameworks/base/services/voiceinteraction/`,
`VoiceInteractionManagerService` mediates assistant sessions, DSP SoundTrigger
bindings, and isolated hotword or visual-query sandboxes.

### 51.17.1 VoiceInteractionManagerService and SoundTrigger Integration

`SystemServer` starts `VoiceInteractionManagerService` during
`startOtherServices()`
(`frameworks/base/services/java/com/android/server/SystemServer.java:2116`).
`VoiceInteractionManagerService`
(`frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/VoiceInteractionManagerService.java:146,245-266`)
publishes `Context.VOICE_INTERACTION_MANAGER_SERVICE` via
`VoiceInteractionManagerServiceStub` and `VoiceInteractionManagerInternal` via
`LocalService`.

At `PHASE_SYSTEM_SERVICES_READY`, `VoiceInteractionManagerService` retrieves
`SoundTriggerInternal` (`VoiceInteractionManagerService.java:265`). When the
active assistant creates a hardware detector,
`createSoundTriggerSessionAsOriginator()` (`:705-730`) calls
`mSoundTriggerInternal.attach()`. It sets `forHotwordDetectionService` when an
active `HotwordDetectionConnection` exists (see Chapter 15, Section 15.16 for
`SoundTriggerService` and `SoundTriggerMiddlewareService`).

In Android 17 (`CINNAMON_BUN`), `ENABLE_RESTRICT_ASSIST_STRUCTURE`
(`VoiceInteractionManagerService.java:165-167`) stops sending view hierarchies
by default. Assistants targeting that SDK level must declare
`usesAssistStructureScreenContent`, hold `READ_ASSIST_STRUCTURE_SCREEN_CONTENT`,
and pass `SHOW_WITH_ASSIST_STRUCTURE_SCREEN_CONTENT`.

### 51.17.2 HotwordDetectionConnection and Isolated Process Sandboxing

`VoiceInteractionManagerServiceImpl`
(`frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/VoiceInteractionManagerServiceImpl.java:909-981`)
validates every detector request in `initAndVerifyDetectorLocked()`. It checks
that the target requires `BIND_HOTWORD_DETECTION_SERVICE` or
`BIND_VISUAL_QUERY_DETECTION_SERVICE`. It also rejects `SERVICE_TYPE_UNRESTRICTED`
and ensures the voice interaction service does not hold those binding
permissions. Finally, it marks any `SharedMemory` read-only with
`OsConstants.PROT_READ` (`:865,903`) and verifies shared isolated process
manifest attributes (`:939-946`).

#### Voice Interaction and Sandboxed Detection Architecture

```mermaid
flowchart LR
    ST["SoundTriggerService<br/>(Ch 15 Sec 15.16)"] -- "KeyphraseRecognitionEvent" --> VIMS["VoiceInteractionManagerService<br/>(system_server)"]
    VIMS --> IMPL["VoiceInteractionManagerServiceImpl"]
    IMPL --> HDC["HotwordDetectionConnection"]
    HDC --> DSP["DspTrustedHotwordDetectorSession"]
    HDC --> SW["SoftwareTrustedHotwordDetectorSession"]
    HDC --> VQ["VisualQueryDetectorSession"]
    DSP -- "bindIsolatedService / PCC" --> HDS["HotwordDetectionService<br/>(isolated / PCC process)"]
    SW -- "bindIsolatedService / PCC" --> HDS
    VQ -- "bindIsolatedService / PCC" --> VQS["VisualQueryDetectionService<br/>(isolated / PCC process)"]
    HDS -- "HotwordAudioStreamCopier<br/>(reliable pipe)" --> VIMS
```

`HotwordDetectionConnection`
(`frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/HotwordDetectionConnection.java:100,120,869-909,1050-1083`)
manages the sandboxed `ServiceConnection` (`ServiceConnector.Impl<ISandboxedDetectionService>`).
For `SERVICE_TYPE_ISOLATED`, it calls `bindIsolatedService()` with instance name
`"hotword_detector_" + mInstanceNumber`, rotating across
`MAX_ISOLATED_PROCESS_NUMBER` (`10`) slots. For `SERVICE_TYPE_PCC`, it calls
`bindService()` and applies the 60-second `BACKOFF_WINDOW_MS` crash backoff
when `implement_backoff_on_pcc_service_crash_v2` is active (`:131,994-1027`;
see Section 51.16.4).

### 51.17.3 Detector Sessions and Audio Stream Egress Limits

`HotwordDetectionConnection.createDetectorLocked()`
(`HotwordDetectionConnection.java:1166-1238`) creates one `DetectorSession`
(`frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/DetectorSession.java:129`)
per detector type in `mDetectorSessions`:

1. **`DspTrustedHotwordDetectorSession`**
    (`frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/DspTrustedHotwordDetectorSession.java:68,72-74,97-189`)
    validates hardware SoundTrigger events in `detectFromDspSourceLocked()`. It
    enforces `VALIDATION_TIMEOUT_MILLIS` (`3000` ms) and
    `MAX_VALIDATION_TIMEOUT_MILLIS` (`4000` ms). Under `ENFORCE_HOTWORD_PHRASE_ID`,
    the sandbox cannot return phrase IDs that hardware did not detect.

2. **`SoftwareTrustedHotwordDetectorSession`**
    (`frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/SoftwareTrustedHotwordDetectorSession.java:64,84-211`)
    runs microphone detection (`detectFromMicrophoneSource()`) and wearable or
    external audio streams when DSP triggering is absent.

3. **`VisualQueryDetectorSession`**
    (`frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/VisualQueryDetectorSession.java:63,118-250`)
    gates `onQueryDetected()` and `onResultDetected()` behind attention state
    (`mEgressingData` from `onAttentionGained()` and `onAttentionLost()`). It
    also enforces `RECORD_AUDIO` and `CAMERA` AppOps and checks
    `Settings.Secure.VISUAL_QUERY_ACCESSIBILITY_DETECTION_ENABLED`.

Before any detected audio or metadata leaves the sandbox, `DetectorSession`
enforces strict egress limits:

- **Permission and AppOps gating.** `DetectorSession.enforcePermissionsForDataDelivery()`
    (`DetectorSession.java:884-900`) checks `RECORD_AUDIO` and the active
    voice-activation AppOp before delivering results.
- **Bundle and field bounds.** `HotwordDetectedResult`
    (`frameworks/base/core/java/android/service/voice/HotwordDetectedResult.java:286-292,393-433`)
    caps `PersistableBundle` extras at `config_hotwordDetectedResultMaxBundleSize`
    (`getMaxBundleSize()`) and clamps offsets, channels, scores, and durations.
- **System-managed pipe copying.** `HotwordAudioStreamCopier`
    (`frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/HotwordAudioStreamCopier.java:59,66-70,113-178,226-294`)
    replaces sandbox `ParcelFileDescriptor` handles with system-created
    `ParcelFileDescriptor.createReliablePipe()` pairs. It charges
    `OPSTR_RECORD_AUDIO_HOTWORD`, caps copy buffers at
    `MAX_COPY_BUFFER_LENGTH_BYTES` (`65_536`, default `32_768`), and logs egressed
    bytes via `HotwordMetricsLogger`.

---

## 51.18 Contextual Search (Circle to Search)

Under `frameworks/base/services/contextualsearch/`, **Contextual Search** powers
Circle to Search. It lets a configured system assistant receive a screen
snapshot and view hierarchy after explicit invocation and token validation.

### 51.18.1 Service Registration and Entrypoints

`SystemServer` starts `ContextualSearchManagerService`
(`frameworks/base/services/java/com/android/server/SystemServer.java:2207-2214`)
when `R.string.config_defaultContextualSearchPackageName` is non-empty.
`ContextualSearchManagerService`
(`frameworks/base/services/contextualsearch/java/com/android/server/contextualsearch/ContextualSearchManagerService.java:104,207-209`)
publishes `Context.CONTEXTUAL_SEARCH_SERVICE` implementing
`IContextualSearchManager.aidl`
(`frameworks/base/core/java/android/app/contextualsearch/IContextualSearchManager.aidl:10-15`).

On the client side, `ContextualSearchManager`
(`frameworks/base/core/java/android/app/contextualsearch/ContextualSearchManager.java:53,162-212`)
defines `@SystemApi` entrypoints for SystemUI triggers (see Chapter 48). These
entrypoints cover navigation handle, home, overview, keyboard shortcut, and
Quick Settings tile invocations. Privileged callers invoke `startContextualSearch()` with
`ACCESS_CONTEXTUAL_SEARCH` and `START_TASKS_FROM_RECENTS`. Foreground apps may
call `startContextualSearchForApp()`
(`ContextualSearchManagerService.java:565-576`), which enforces
`enforceForegroundApp()` (`:476-488`).

### 51.18.2 Ephemeral Token Issuance and Gated Handoff

In `startContextualSearchInternal()` (`ContextualSearchManagerService.java:595-618`),
the service executes three gated steps:

1. **Issue a single-use `CallbackToken`.** `issueToken()` (`:533-554`) allocates
    a `CallbackToken`
    (`frameworks/base/core/java/android/app/contextualsearch/CallbackToken.java:46,75-107`)
    valid for `MAX_TOKEN_VALID_DURATION_MS` (10 minutes, `:109`).

2. **Capture screenshot and request `AssistStructure`.** Under
    `Binder.withCleanCallingIdentity()`, `getContextualSearchIntent()` (`:336-426`)
    checks `mAtmInternal.isAssistDataAllowed()`. When allowed, it triggers
    `AssistDataRequester` (`OP_ASSIST_STRUCTURE` and `OP_ASSIST_SCREENSHOT`) and
    attaches `WindowManagerInternal.takeContextualSearchScreenshot()` (`:399-410`)
    plus `EXTRA_VISIBLE_PACKAGE_NAMES`. When disallowed, it omits the screenshot
    and package list, keeping only `EXTRA_FLAG_SECURE_FOUND` and
    `EXTRA_IS_MANAGED_PROFILE_VISIBLE`.

3. **Launch and redeem state.** `invokeContextualSearchIntent()` (`:443-458`)
    launches the non-exported `ACTION_LAUNCH_CONTEXTUAL_SEARCH` activity without
    animations. The activity redeems `CallbackToken.getContextualSearchState()`
    once (`:621-682`, optionally refreshing under `Flags.enableTokenRefresh()`) to
    receive `ContextualSearchState`
    (`frameworks/base/core/java/android/app/contextualsearch/ContextualSearchState.java:40-56`).

### 51.18.3 Shell Overrides and Flags

`ContextualSearchManagerShellCommand`
(`frameworks/base/services/contextualsearch/java/com/android/server/contextualsearch/ContextualSearchManagerShellCommand.java:24-75`)
exposes `cmd contextual_search set temporary-package [PACKAGE_NAME DURATION]`
(capped at 2 minutes) and `set token-duration [DURATION]` (capped at 10
minutes). `enforceOverridingPermission()`
(`ContextualSearchManagerService.java:490-500`) restricts overrides to shell,
root, and system UIDs.

Feature flags live in
`frameworks/base/core/java/android/app/contextualsearch/flags.aconfig`
(`enable_service`, `enable_token_refresh`, `multi_window_screen_context`,
`contextual_search_prevent_self_capture`, `enable_qs_contextual_search_tile`,
`grant_system_alert_window_permission`) and
`frameworks/base/services/contextualsearch/flags/flags.aconfig`
(`enable_exclude_persistent_ui`).

---

## 51.19 UI and View Translation

Under `frameworks/base/services/translation/`, Android provides system-managed
inline UI translation for `View` hierarchies without exposing view trees to
unprivileged callers.

### 51.19.1 `TranslationManagerService` and `RemoteTranslationService`

`SystemServer` starts `TranslationManagerService` unconditionally during
`startOtherServices()`
(`frameworks/base/services/java/com/android/server/SystemServer.java:3161-3162`).
`TranslationManagerService`
(`frameworks/base/services/translation/java/com/android/server/translation/TranslationManagerService.java:67-80,150-328`)
extends `AbstractMasterSystemService` and resolves
`R.string.config_defaultTranslationService` with
`PACKAGE_UPDATE_POLICY_REFRESH_EAGER`. It publishes
`Context.TRANSLATION_MANAGER_SERVICE` (`ITranslationManager.aidl`) and requires
`MANAGE_UI_TRANSLATION` for management and UI state updates.

Per user, `TranslationManagerServiceImpl`
(`frameworks/base/services/translation/java/com/android/server/translation/TranslationManagerServiceImpl.java:78-80,154-227`)
extends `AbstractPerUserSystemService`. It binds lazily to the configured
`TranslationService` via `RemoteTranslationService`
(`frameworks/base/services/translation/java/com/android/server/translation/RemoteTranslationService.java:35-96`),
which extends `ServiceConnector.Impl<ITranslationService>` and forwards
`onTranslationCapabilitiesRequest()` and `onCreateTranslationSession()` calls.

### 51.19.2 View Translation Session Binding (`UiTranslationManager`)

Privileged controllers drive inline view translation through
`UiTranslationManager`
(`frameworks/base/core/java/android/view/translation/UiTranslationManager.java:93,194-200`,
`Context.UI_TRANSLATION_SERVICE`), passing `TranslationSpec`s, `AutofillId`s,
and an `ActivityId`. In `system_server`,
`TranslationManagerServiceImpl.updateUiTranslationStateLocked()`
(`TranslationManagerServiceImpl.java:261-357`) resolves the activity via
`ActivityTaskManagerInternal.getAttachedNonFinishingActivityForTask()` and calls
`candidateActivityTokens.getApplicationThread().updateUiTranslationState()`. It
also tracks active sessions in `mActiveTranslations` with `linkToDeath()` and
notifies registered `UiTranslationStateCallback` listeners. Inside the app
process, `UiTranslationController` invokes `View.onCreateViewTranslationRequest()`
and `View.onViewTranslationResponse()` (see Chapter 25, Section 25.14).

---

## 51.20 Intelligence Delegation Services (`AbstractMasterSystemService` Catalog)

Several AOSP intelligence subsystems share the same thin `system_server`
delegation pattern built on `AbstractMasterSystemService` and
`AbstractPerUserSystemService`.

### 51.20.1 The `AbstractMasterSystemService` / `AbstractPerUserSystemService` Pattern

`AbstractMasterSystemService`
(`frameworks/base/services/core/java/com/android/server/infra/AbstractMasterSystemService.java:83-128`)
implements a `SystemService` facade in `system_server`. It resolves an
OEM-configured service name with `FrameworkResourcesServiceNameResolver` and
caches one `AbstractPerUserSystemService`
(`frameworks/base/services/core/java/com/android/server/infra/AbstractPerUserSystemService.java:49-50`)
per user. It also watches `UserManager` restrictions, package update/restart
policies (`PACKAGE_UPDATE_POLICY_*` and `PACKAGE_RESTART_POLICY_*`), and
temporary shell overrides.

Each per-user instance verifies the remote service's `BIND_*` permission and
binds asynchronously outside `system_server` through `AbstractRemoteService` or
`ServiceConnector.Impl`. `ContentCaptureManagerService` (Section 51.7) and
`TranslationManagerService` (Section 51.19) follow this same base pattern.

### 51.20.2 Catalog of the Seven Dedicated Delegation Directories

Seven directories under `frameworks/base/services/` use this pattern to delegate
specialized UI, audio, captioning, speech, and visual-effect intelligence:

| Directory (`frameworks/base/services/...`) | Master / Per-User / Remote Classes | `Context` Service and Config Resource | Permission / Binding Boundary | Book Cross-Reference |
|---|---|---|---|---|
| `smartspace/` | `SmartspaceManagerService`, `SmartspacePerUserService`, `RemoteSmartspaceService` | `SMARTSPACE_SERVICE`, `config_defaultSmartspaceService` | `MANAGE_SMARTSPACE`; `SmartspaceService.SERVICE_INTERFACE` | Chapter 48 (`KeyguardSmartspaceRepository`), Chapter 49 |
| `contentsuggestions/` | `ContentSuggestionsManagerService`, `ContentSuggestionsPerUserService`, `RemoteContentSuggestionsService` | `CONTENT_SUGGESTIONS_SERVICE`, `config_defaultContentSuggestionsService` | `MANAGE_CONTENT_SUGGESTIONS` or recents caller; `BIND_CONTENT_SUGGESTIONS_SERVICE` | Chapter 49 (Recents/Overview) |
| `searchui/` | `SearchUiManagerService`, `SearchUiPerUserService`, `RemoteSearchUiService` | `SEARCH_UI_SERVICE`, `config_defaultSearchUiService` | `MANAGE_SEARCH_UI`; `SearchUiService.SERVICE_INTERFACE` | Chapter 49 (`SearchUiManager`, `AllAppsSearchUiDelegate`) |
| `musicrecognition/` | `MusicRecognitionManagerService`, `MusicRecognitionManagerPerUserService`, `RemoteMusicRecognitionService` | `MUSIC_RECOGNITION_SERVICE`, `config_defaultMusicRecognitionService` | `MANAGE_MUSIC_RECOGNITION`; `BIND_MUSIC_RECOGNITION_SERVICE`; 40 s idle unbind | Section 51.10 (audio streaming) |
| `systemcaptions/` | `SystemCaptionsManagerService`, `SystemCaptionsManagerPerUserService`, `RemoteSystemCaptionsManagerService` | No public `Context` binder; `config_defaultSystemCaptionsManagerService` | Eager package refresh; binds `android.service.systemcaptions.SystemCaptionsManagerService` | Chapter 46 (Live Caption accessibility) |
| `texttospeech/` | `TextToSpeechManagerService`, `TextToSpeechManagerPerUserService` | `TEXT_TO_SPEECH_MANAGER_SERVICE`, no default overlay | `TextToSpeechSessionConnection` (`ServiceConnector.Impl<ITextToSpeechService>`) | Chapter 46 (`TextToSpeech`) |
| `wallpapereffectsgeneration/` | `WallpaperEffectsGenerationManagerService`, `WallpaperEffectsGenerationPerUserService`, `RemoteWallpaperEffectsGenerationService` | `WALLPAPER_EFFECTS_GENERATION_SERVICE`, `config_defaultWallpaperEffectsGenerationService` | `MANAGE_WALLPAPER_EFFECTS_GENERATION`; `BIND_WALLPAPER_EFFECTS_GENERATION_SERVICE`; 120 s idle unbind | Chapter 48 (SystemUI wallpaper) |

---

## 51.21 Try It

### Exercise 51-1: Inspect AppFunction Metadata in AppSearch

AppSearch registers no shell command (`cmd appsearch` does not exist). The
service is published as `app_search`, and `AppSearchManagerService` implements
no `onShellCommand`. Inspect the indexed metadata through the AppFunctions
service instead:

```bash
# Dump the AppFunctions service state (includes metadata sync status)
adb shell dumpsys app_function

# List indexed app functions
adb shell cmd app_function list-app-functions --user 0
```

To query the raw AppSearch documents, use the platform AppSearch APIs from a
test app with a `GlobalSearchSession`. The static AppFunction metadata lives
in the `apps-db` database. The runtime metadata lives in `appfunctions-db`
(51.2.11).

### Exercise 51-2: AppFunctionManagerService Shell Commands

`AppFunctionManagerServiceShellCommand` exposes discovery, execution, and
allowlist inspection commands under `cmd app_function`:

```bash
# Check AppFunctions service status
adb shell dumpsys app_function

# List allowlisted agents and target mappings (appInteractionAccessControlEnabled)
adb shell cmd app_function list-agents
adb shell cmd app_function list-targets-for-agent --agent com.example.agent
adb shell cmd app_function list-agents-for-target --target com.example.target

# Check whether a specific function is enabled
adb shell cmd app_function is-enabled \
    --package com.example.target \
    --function "createNote"

# Configure AppInteractionManagerService test session timeout
adb shell cmd app_interaction set-test-session-timeout --timeout 60000
```

### Exercise 51-3: Implement a Minimal AppFunctionService

Create a service that exposes a "createNote" function:

```java
public class NoteAppFunctionService extends AppFunctionService {

    @Override
    public void onExecuteFunction(
            ExecuteAppFunctionRequest request,
            String callingPackage,
            SigningInfo callingPackageSigningInfo,
            CancellationSignal cancellationSignal,
            OutcomeReceiver<ExecuteAppFunctionResponse, AppFunctionException> callback) {

        String functionId = request.getFunctionIdentifier();

        if ("createNote".equals(functionId)) {
            GenericDocument params = request.getParameters();
            String title = params.getPropertyString("title");
            String body = params.getPropertyString("body");

            // Create the note in your app's database
            long noteId = createNoteInDb(title, body);

            // Build response
            GenericDocument result = new GenericDocument.Builder<>("", "", "NoteResult")
                    .setPropertyLong(
                            ExecuteAppFunctionResponse.PROPERTY_RETURN_VALUE, noteId)
                    .build();

            callback.onResult(new ExecuteAppFunctionResponse(result));
        } else {
            callback.onError(new AppFunctionException(
                    AppFunctionException.ERROR_FUNCTION_NOT_FOUND,
                    "Unknown function: " + functionId));
        }
    }
}
```

Register in `AndroidManifest.xml`:

```xml
<service android:name=".NoteAppFunctionService"
         android:permission="android.permission.BIND_APP_FUNCTION_SERVICE"
         android:exported="true">
    <intent-filter>
        <action android:name="android.app.appfunctions.AppFunctionService" />
    </intent-filter>
</service>
```

### Exercise 51-4: Call an AppFunction

```java
AppFunctionManager afm = context.getSystemService(AppFunctionManager.class);

GenericDocument params = new GenericDocument.Builder<>("", "", "CreateNoteParams")
        .setPropertyString("title", "Meeting Notes")
        .setPropertyString("body", "Discuss Q3 roadmap")
        .build();

ExecuteAppFunctionRequest request = new ExecuteAppFunctionRequest.Builder(
        "com.example.noteapp", "createNote")
        .setParameters(params)
        .build();

CancellationSignal cancellation = new CancellationSignal();

afm.executeAppFunction(request, executor, cancellation,
        new OutcomeReceiver<>() {
            @Override
            public void onResult(ExecuteAppFunctionResponse response) {
                GenericDocument result = response.getResultDocument();
                long noteId = result.getPropertyLong(
                        ExecuteAppFunctionResponse.PROPERTY_RETURN_VALUE);
                Log.d(TAG, "Created note with ID: " + noteId);
            }

            @Override
            public void onError(AppFunctionException error) {
                Log.e(TAG, "Error: " + error.getErrorCode()
                        + " (" + error.getErrorCategory() + ")");
            }
        });
```

### Exercise 51-5: Computer Control Session

Request a computer control session and take a screenshot:

```java
ComputerControlExtensions extensions =
        ComputerControlExtensions.getInstance(context);
if (extensions == null) {
    Log.w(TAG, "Computer Control not available on this device");
    return;
}

// The builder takes a Context; there are no display-geometry setters —
// the session display's size and density are chosen server-side (51.3.4).
ComputerControlSession.Params params =
        new ComputerControlSession.Params.Builder(context)
                .setName("my-automation-session")
                .setTargetPackageNames(List.of("com.example.target"))
                .build();

extensions.requestSession(params, executor,
        new ComputerControlSession.Callback() {
            @Override
            public void onSessionPending(IntentSender intentSender) {
                // Show user approval UI
                startIntentSenderForResult(intentSender, REQUEST_CODE, ...);
            }

            @Override
            public void onSessionCreated(ComputerControlSession session) {
                // Launch an app
                session.launchApplication("com.example.target");

                // Set up stability listener
                session.setStabilityListener(executor, () -> {
                    // UI is stable; request a screenshot asynchronously
                    session.requestScreenshot(executor, new OutcomeReceiver<>() {
                        @Override
                        public void onResult(Image screenshot) {
                            processScreenshot(screenshot);
                            screenshot.close();
                        }
                        @Override
                        public void onError(ComputerControlSession.ScreenshotException e) {
                            Log.w(TAG, "Screenshot failed: " + e.getErrorCode());
                        }
                    }, null);
                });
            }

            @Override
            public void onSessionCreationFailed(int errorCode) {
                Log.e(TAG, "Session creation failed: " + errorCode);
            }

            @Override
            public void onSessionClosed() {
                Log.d(TAG, "Session closed");
            }
        });
```

### Exercise 51-6: Inspect NNAPI Devices

```bash
# List NNAPI accelerator HAL instances (no dumpsys service exists;
# the NNAPI runtime is an in-process library). From code, enumerate
# devices via ANeuralNetworks_getDeviceCount / ANeuralNetworks_getDevice.
adb shell lshal | grep neuralnetworks

# Run the NNAPI sample test
adb shell /data/local/tmp/NeuralNetworksTest_static \
    --gtest_filter=*TrivialModel*
```

### Exercise 51-7: OnDeviceIntelligence Shell Commands

```bash
# Check OnDeviceIntelligence service status
adb shell dumpsys on_device_intelligence

# Query the configured remote service components
adb shell cmd on_device_intelligence get-services

# Override both services temporarily (for testing) — positional args:
# [IntelligenceServiceComponentName] [InferenceServiceComponentName] [DURATION]
adb shell cmd on_device_intelligence set-temporary-services \
    com.example.test/.TestIntelligenceService \
    com.example.test/.TestInferenceService \
    60000
```

### Exercise 51-8: Explore Content Capture

```bash
# Check Content Capture status
adb shell dumpsys content_capture

# Enable content capture debugging
adb shell settings put secure content_capture_enabled 1

# Dump service state without session history
# (the only dump options are --no-history and --help)
adb shell dumpsys content_capture --no-history
```

### Exercise 51-9: AdServices Status Debugging

```bash
# Check AdServices status (the system service is named adservices_manager)
adb shell dumpsys adservices_manager
```

In Android 17 QPR2, `TopicsServiceImpl`, `AdSelectionServiceImpl`,
`CustomAudienceServiceImpl`, and `ProtectedSignalsServiceImpl` return
`STATUS_ADSERVICES_DISABLED` (`adservices_deprecated`), so `TopicsManager.getTopics()`
no longer runs on-device epoch classification.

### Exercise 51-10: Build and Test AppFunctions

```bash
# Build the AppFunctions service library
cd $AOSP_ROOT
m services.appfunctions

# Run unit tests
atest AppFunctionManagerServiceImplTest

# Run CTS tests for AppFunctions
atest CtsAppFunctionTestCases
```

### Exercise 51-11: Implement a ComputerControlSession Callback

```java
public class AutomationCallback implements ComputerControlSession.Callback {

    private ComputerControlSession mSession;

    @Override
    public void onSessionPending(IntentSender intentSender) {
        // In a real app, present this to the user for approval
        Log.d(TAG, "Session pending user approval");
        try {
            startIntentSenderForResult(intentSender, REQUEST_CODE,
                    null, 0, 0, 0);
        } catch (IntentSender.SendIntentException e) {
            Log.e(TAG, "Failed to start approval UI", e);
        }
    }

    @Override
    public void onSessionCreated(ComputerControlSession session) {
        mSession = session;
        Size displaySize = session.getDisplaySize();
        Log.d(TAG, "Session created with display size: " + displaySize);

        // Launch the target app
        session.launchApplication("com.example.target");

        // Wait for stability before taking action
        session.setStabilityListener(Runnable::run, () -> {
            session.requestScreenshot(Runnable::run, new OutcomeReceiver<>() {
                @Override
                public void onResult(Image screenshot) {
                    analyzeAndAct(session, screenshot);
                    screenshot.close();
                }
                @Override
                public void onError(ComputerControlSession.ScreenshotException e) {
                    Log.w(TAG, "Screenshot failed: " + e.getErrorCode());
                }
            }, null);
        });
    }

    private void analyzeAndAct(ComputerControlSession session, Image image) {
        // Example: tap the center of the screen
        int centerX = image.getWidth() / 2;
        int centerY = image.getHeight() / 2;
        session.tap(centerX, centerY);

        // Example: type text into a field
        session.insertText("Hello from AI", /* replaceExisting= */ true,
                /* commit= */ false);

        // Example: swipe down
        session.swipe(centerX, 200, centerX, 800);
    }

    @Override
    public void onSessionCreationFailed(int errorCode) {
        switch (errorCode) {
            case ComputerControlSession.ERROR_SESSION_LIMIT_REACHED:
                Log.w(TAG, "Too many sessions");
                break;
            case ComputerControlSession.ERROR_DEVICE_LOCKED:
                Log.w(TAG, "Device is locked");
                break;
            case ComputerControlSession.ERROR_PERMISSION_DENIED:
                Log.w(TAG, "User denied permission");
                break;
        }
    }

    @Override
    public void onSessionClosed() {
        Log.d(TAG, "Session closed");
        mSession = null;
    }
}
```

### Exercise 51-12: Query OnDeviceIntelligence Features

```java
OnDeviceIntelligenceManager odim =
        context.getSystemService(OnDeviceIntelligenceManager.class);
if (odim == null) {
    Log.w(TAG, "OnDeviceIntelligence not available");
    return;
}

// Check implementation version
odim.getVersion(executor, version -> {
    Log.d(TAG, "ODI version: " + version);
});

// List available features
odim.listFeatures(executor, new OutcomeReceiver<>() {
    @Override
    public void onResult(List<Feature> features) {
        for (Feature feature : features) {
            Log.d(TAG, "Feature: " + feature.getId()
                    + " params: " + feature.getFeatureParams());

            // Get feature details
            odim.getFeatureDetails(feature, executor, new OutcomeReceiver<>() {
                @Override
                public void onResult(FeatureDetails details) {
                    Log.d(TAG, "Feature details: " + details);
                }
                @Override
                public void onError(OnDeviceIntelligenceException e) {
                    Log.e(TAG, "Failed: " + e.getErrorCode());
                }
            });
        }
    }

    @Override
    public void onError(OnDeviceIntelligenceException e) {
        Log.e(TAG, "Failed to list features: " + e.getErrorCode());
    }
});
```

### Exercise 51-13: Use AppSearch for Function Discovery

```java
AppSearchManager appSearchManager =
        context.getSystemService(AppSearchManager.class);

// Create a search session on the static-metadata database
// (the database name is a constructor argument)
AppSearchManager.SearchContext searchContext =
        new AppSearchManager.SearchContext.Builder("apps-db")
                .build();

appSearchManager.createSearchSession(searchContext, executor, result -> {
    AppSearchSession session = result.getResultValue();

    // Search for functions that handle "CreateNote"
    SearchSpec searchSpec = new SearchSpec.Builder()
            .addFilterSchemas("AppFunctionStaticMetadata")
            .setRankingStrategy(SearchSpec.RANKING_STRATEGY_RELEVANCE_SCORE)
            .build();

    SearchResults results = session.search("CreateNote", searchSpec);
    results.getNextPage(executor, page -> {
        for (SearchResult searchResult : page.getResultValue()) {
            GenericDocument doc = searchResult.getGenericDocument();
            String functionId = doc.getPropertyString("functionId");
            String packageName = doc.getNamespace();
            Log.d(TAG, "Found function: " + functionId
                    + " in package: " + packageName);
        }
    });
});
```

### Exercise 51-14: App Interaction Access Management

In Android 17 QPR2, access-flag management lives on `AppInteractionManager`
(`MANAGE_APP_INTERACTION_ACCESS`), while function enabled-state queries remain
on `AppFunctionManager`:

```java
AppInteractionManager aim = context.getSystemService(AppInteractionManager.class);
AppFunctionManager afm = context.getSystemService(AppFunctionManager.class);

String interactorPackage = "com.example.agent";
String targetPackage = "com.example.noteapp";

// Inspect current access flags for an (interactor, target) pair
int flags = aim.getAccessFlags(interactorPackage, targetPackage);
boolean userGranted = (flags & AppInteractionManager.ACCESS_FLAG_USER_GRANTED) != 0;
boolean userRevoked = (flags & AppInteractionManager.ACCESS_FLAG_USER_REVOKED) != 0;
Log.d(TAG, "granted=" + userGranted + " revoked=" + userRevoked);

// Check function enabled state on AppFunctionManager
afm.isAppFunctionEnabled("createNote", targetPackage, executor,
        new OutcomeReceiver<>() {
            @Override
            public void onResult(Boolean isEnabled) {
                Log.d(TAG, "Function enabled: " + isEnabled);
            }
            @Override
            public void onError(Exception e) {
                Log.e(TAG, "Function not found", e);
            }
        });
```

### Exercise 51-15: NNAPI Model Building (C API)

```c
#include <NeuralNetworks.h>

// Create a model
ANeuralNetworksModel* model;
ANeuralNetworksModel_create(&model);

// Add input operand (1x3x3x1 float tensor)
uint32_t inputDims[] = {1, 3, 3, 1};
ANeuralNetworksOperandType inputType = {
    .type = ANEURALNETWORKS_TENSOR_FLOAT32,
    .dimensionCount = 4,
    .dimensions = inputDims,
    .scale = 0.0f,
    .zeroPoint = 0
};
ANeuralNetworksModel_addOperand(model, &inputType);

// Add filter operand (1x2x2x1 float tensor)
uint32_t filterDims[] = {1, 2, 2, 1};
ANeuralNetworksOperandType filterType = {
    .type = ANEURALNETWORKS_TENSOR_FLOAT32,
    .dimensionCount = 4,
    .dimensions = filterDims
};
ANeuralNetworksModel_addOperand(model, &filterType);

// Add bias operand
uint32_t biasDims[] = {1};
ANeuralNetworksOperandType biasType = {
    .type = ANEURALNETWORKS_TENSOR_FLOAT32,
    .dimensionCount = 1,
    .dimensions = biasDims
};
ANeuralNetworksModel_addOperand(model, &biasType);

// Add scalar operands for padding, stride, activation
ANeuralNetworksOperandType scalarType = {
    .type = ANEURALNETWORKS_INT32
};
for (int i = 0; i < 4; i++) {
    ANeuralNetworksModel_addOperand(model, &scalarType);
}

// Add output operand (1x2x2x1 float tensor)
uint32_t outputDims[] = {1, 2, 2, 1};
ANeuralNetworksOperandType outputType = {
    .type = ANEURALNETWORKS_TENSOR_FLOAT32,
    .dimensionCount = 4,
    .dimensions = outputDims
};
ANeuralNetworksModel_addOperand(model, &outputType);

// Add CONV_2D operation
uint32_t inputIndexes[] = {0, 1, 2, 3, 4, 5, 6};
uint32_t outputIndexes[] = {7};
ANeuralNetworksModel_addOperation(model,
    ANEURALNETWORKS_CONV_2D,
    7, inputIndexes,
    1, outputIndexes);

// Mark inputs/outputs and finish
uint32_t modelInputs[] = {0};
uint32_t modelOutputs[] = {7};
ANeuralNetworksModel_identifyInputsAndOutputs(model,
    1, modelInputs, 1, modelOutputs);
ANeuralNetworksModel_finish(model);

// Compile
ANeuralNetworksCompilation* compilation;
ANeuralNetworksCompilation_create(model, &compilation);
ANeuralNetworksCompilation_setPreference(compilation,
    ANEURALNETWORKS_PREFER_FAST_SINGLE_ANSWER);
ANeuralNetworksCompilation_finish(compilation);

// Execute
ANeuralNetworksExecution* execution;
ANeuralNetworksExecution_create(compilation, &execution);
// ... set inputs, run, get outputs

// Cleanup
ANeuralNetworksExecution_free(execution);
ANeuralNetworksCompilation_free(compilation);
ANeuralNetworksModel_free(model);
```

### Exercise 51-16: AppFunction and AppInteraction Inspection via ADB

In Android 17 QPR2, `cmd app_function` inspects indexed functions, agent/target
allowlist mappings, and enabled states (`AppFunctionManagerServiceShellCommand`):

```bash
# List the agents and target mappings the framework considers allowlisted
adb shell cmd app_function list-agents
adb shell cmd app_function list-targets-for-agent --agent com.example.agent
adb shell cmd app_function list-agents-for-target --target com.example.noteapp

# Enable or disable a specific function on the target
adb shell cmd app_function set-enabled \
    --package com.example.noteapp --function createNote --state enable

# Override the AppInteractionManagerService test session timeout
adb shell cmd app_interaction set-test-session-timeout --timeout 60000
adb shell cmd app_interaction reset-test-session-timeout
```

There is no longer a `Settings.Secure` allowlist string or an access-history
content provider. Agent eligibility comes from the platform `AllowlistManager`
(51.2.16). Interactions are recorded to statsd (51.2.8) and
`AppInteractionHistoryProvider` (51.12.6).

### Exercise 51-17: Implement AppFunction with Attribution

```java
// Caller side: include attribution in request
AppInteractionAttribution attribution =
        new AppInteractionAttribution.Builder(
                AppInteractionAttribution.INTERACTION_TYPE_USER_QUERY)
        .setInteractionUri(Uri.parse("myapp://conversation/123"))
        .build();

ExecuteAppFunctionRequest request = new ExecuteAppFunctionRequest.Builder(
        "com.example.noteapp", "createNote")
        .setParameters(params)
        .setAttribution(attribution)
        .build();
```

```java
// Target side: read attribution
@Override
public void onExecuteFunction(
        ExecuteAppFunctionRequest request,
        String callingPackage,
        SigningInfo callingPackageSigningInfo,
        CancellationSignal cancellationSignal,
        OutcomeReceiver<ExecuteAppFunctionResponse, AppFunctionException> callback) {

    // Check who is calling
    Log.d(TAG, "Called by: " + callingPackage);

    // Read attribution if present
    AppInteractionAttribution attribution = request.getAttribution();
    if (attribution != null) {
        Log.d(TAG, "Interaction type: " + attribution.getInteractionType());
        Log.d(TAG, "Interaction URI: " + attribution.getInteractionUri());
    }

    // Handle cancellation
    cancellationSignal.setOnCancelListener(() -> {
        Log.d(TAG, "Request cancelled");
        callback.onError(new AppFunctionException(
                AppFunctionException.ERROR_CANCELLED,
                "User cancelled the request"));
    });

    // Execute function on background thread
    executor.execute(() -> {
        try {
            GenericDocument result = executeFunction(request);
            callback.onResult(new ExecuteAppFunctionResponse(result));
        } catch (Exception e) {
            callback.onError(new AppFunctionException(
                    AppFunctionException.ERROR_APP_UNKNOWN_ERROR,
                    e.getMessage()));
        }
    });
}
```

### Exercise 51-18: AppFunction with URI Grants

```java
// Target side: return a URI grant in the response
@Override
public void onExecuteFunction(
        ExecuteAppFunctionRequest request,
        String callingPackage,
        SigningInfo callingPackageSigningInfo,
        CancellationSignal cancellationSignal,
        OutcomeReceiver<ExecuteAppFunctionResponse, AppFunctionException> callback) {

    // Create the document
    Uri documentUri = createDocument(request.getParameters());

    // Build response with URI grant
    GenericDocument result = new GenericDocument.Builder<>("", "", "DocumentResult")
            .setPropertyString(
                    ExecuteAppFunctionResponse.PROPERTY_RETURN_VALUE,
                    documentUri.toString())
            .build();

    // Create URI grant for the caller (plain constructor; no Builder)
    AppFunctionUriGrant uriGrant = new AppFunctionUriGrant(
            documentUri, Intent.FLAG_GRANT_READ_URI_PERMISSION);

    callback.onResult(new ExecuteAppFunctionResponse(
            result, Bundle.EMPTY, List.of(uriGrant)));
}
```

### Exercise 51-19: Computer Control with Mirror Display

```java
// Create a session with a mirror for human observation
ComputerControlSession session = ...; // from callback

// The extension library's MirrorView hosts the mirror inside the agent's own UI
// (it may only be attached to a secure, trusted display).
MirrorView mirrorView = findViewById(R.id.agent_mirror);

// Obtain a platform InteractiveMirror for the session and attach it to the view.
InteractiveMirror mirror = session.createInteractiveMirror(
        a11yEmbeddedConnectionReceiver);

// Let the human take over interactively while the agent watches:
mirror.setInteractive(true);
mirror.resize(720, 1280);

// When done, clean up
mirror.close();
session.close();
```

The Android 17 `InteractiveMirror` exposes `setInteractive`, `resize`,
`updateInsets`, and `close`; there is no `sendTouchEvent` on the mirror. User
touches flow through the mirror surface when it is interactive. Agent actions
still go through `tap`/`swipe`/`insertText` on the session.

### Exercise 51-20: Debugging Common AppFunction Issues

**Problem: Function not found**
```bash
# Check if the target has an AppFunctionService
adb shell dumpsys package com.example.noteapp | grep -A5 "AppFunctionService"

# Check if metadata is indexed (no cmd appsearch exists; use the
# AppFunctions shell command instead)
adb shell cmd app_function list-app-functions --package com.example.noteapp
```

**Problem: Permission denied**
```bash
# Check if agent has EXECUTE_APP_FUNCTIONS
adb shell dumpsys package com.example.agent | grep EXECUTE_APP_FUNCTIONS

# Check if agent is in allowlist
adb shell cmd app_function list-agents

# Check valid targets for a specific agent
adb shell cmd app_function list-targets-for-agent --agent com.example.agent
```

**Problem: Function is disabled**
```bash
# Check function enabled state
adb shell cmd app_function is-enabled \
    --package com.example.noteapp \
    --function "createNote"

# Re-enable a function
adb shell cmd app_function set-enabled \
    --package com.example.noteapp \
    --function "createNote" \
    --state enable
```

**Problem: Service binding timeout**
```bash
# Check if the service is running
adb shell dumpsys activity services | grep AppFunctionService

# Check for ANR issues
adb shell dumpsys activity anr | grep appfunction

# Enable verbose logging
adb shell setprop log.tag.AppFunctionsServiceCall VERBOSE
adb logcat -s AppFunctionsServiceCall
```

### Exercise 51-21: Trace an AppFunction Execution End-to-End

Use systrace/perfetto to observe the complete flow:

```bash
# Start a perfetto trace capturing binder transactions
adb shell perfetto \
    -c - --txt \
    -o /data/misc/perfetto-traces/appfunctions.perfetto-trace \
    <<EOF
buffers: {
    size_kb: 63488
    fill_policy: RING_BUFFER
}
data_sources: {
    config {
        name: "linux.ftrace"
        ftrace_config {
            ftrace_events: "binder/binder_transaction"
            ftrace_events: "binder/binder_transaction_received"
            atrace_categories: "am"
            atrace_categories: "wm"
        }
    }
}
duration_ms: 10000
EOF

# Trigger an app function execution during the trace
# Then pull and analyze the trace
adb pull /data/misc/perfetto-traces/appfunctions.perfetto-trace .
```

---

## Summary

This chapter traced Android's AI infrastructure from high-level SDK APIs
through system services to hardware accelerators and isolated processes.

**AppFunctions** introduced a standardized mechanism for AI agents to invoke
app functionality. It matured in Android 17 with runtime function registration,
discovery/state/observation APIs, and `AllowlistManager`-backed allowlisting.
In Android 17 QPR2, per-(interactor, target) access control moves to
`AppInteractionManagerService` and `AppInteractionAccessService`.
`AppFunctionSafetyEvaluationHelper` adds optional pre-request and post-response
safety checks through `SafetyEvaluatorManagerService`, and functions can restrict
callers with `AppFunctionStaticMetadata.accessLevel`.

**Computer Control** enables AI agents to interact with arbitrary apps through
a virtual display. In Android 17 QPR2, platform session inputs and screenshots
use asynchronous `OutcomeReceiver` and `CancellationSignal` callbacks serialized
by `AsyncInteraction`. `ComputerControlAccessibilityProxy` and `VirtualDevice`
ownership move to `system_server`, while `AllowlistManager`,
`AppInteractionAccessService`, `startShortcut()`, and cross-device notification
and authentication controls harden the session boundary.

**OnDeviceIntelligence** provides a dual-service architecture where an OEM
intelligence service manages model weights while a sandboxed isolated process
performs inference. Android 17 QPR2 adds direct `GatewaySession` bindings for
PCC apps (`on_device_intelligence_26q4`), `OnDeviceModel.prewarm()`, embedding
lifecycle dates, and `ContentProtectionModel` scanning.

**NNAPI** provides a C API for neural network inference in `packages/modules/NeuralNetworks/`.
In Android 17 QPR2, `android.hardware.neuralnetworks` (`IDevice`) is removed
from `compatibility_matrix.202704.xml`, bundled vendor stacks are retired, and
on-device acceleration shifts toward `NpuManager` (Chapter 53) and LiteRT.

**OnDevicePersonalization** implements federated learning with TFLite in an
isolated process, keeping training data on-device while producing
privacy-preserving aggregate models (now `@Deprecated` under `odp_depreciation_enabled`).

**Content Capture, TextClassifier, and AppPrediction** form the passive
intelligence layer. They capture UI state, classify text entities, and
predict app usage to power smart features across the system.

**AppSearch** provides the on-device indexing engine that underpins function
discovery, content search, and metadata management. Android 17 QPR2 adds
bidirectional `AegisBackend` / `AiSealBackend` VM migration, `maintainAnnIndex`
jobs, client-side pagination, and enterprise schema hardening.

**AdServices** in Android 17 QPR2 tears down its on-device Privacy Sandbox
execution classes under `adservices_deprecated` and
`sdk_sandbox_api_deprecation`, returning `STATUS_ADSERVICES_DISABLED` from
`TopicsServiceImpl`, `AdSelectionServiceImpl`, `CustomAudienceServiceImpl`, and
`ProtectedSignalsServiceImpl`.

**AiSeal** hosts on-device AI payloads inside a protected virtual machine the
host cannot inspect. It exposes `AiSealManager.connectService()` over vsock and
ties per-user encrypted storage to host CE-key lock state via
reverse-registered `IAiSealInternalService`. Android 17 QPR2 adds DMA buffer
donation (`DonateMemoryBufferRequest`), while Chapter 56 covers the
protected-VM machinery.

**PersonalContext and Private Compute Core (PCC) v2** split responsibilities cleanly.
In Android 17 QPR2, `PersonalContextManagerService` remains active in
`system_server` with `AppBinderService`, `SurfaceEmbeddedInsightRenderer`, and
`AttributionHandlerService`, even though Android 17 QPR2 emptied
`packages/apps/PersonalContext/`. Beside it, **PCC Framework v2**
(`PccSandboxManagerService` and `PccSandboxManagerServiceImpl`) adds SQLite-backed
`AuditLogDatabaseManager` logging, screened `EgressReceiverService` assistant
egress (`ContentProtectionHandler`, `AssistantQueryEgressRateLimiter`, and
`EgressReminderHandler`), and `DataMigrationToPccService`. `FileService` and
`InstalldProcessor` complement this migration flow with `AppDataFileSource` to
`PccTarget` moves and copies.

**ContentSafety** pairs a privileged broker (`ContentSafetyService`) with an
isolated inference sandbox (`ContentSafetySandboxedService`), adding
`ClassifiableContent`-based v2 classification and `ContentSafetyAppService`
under Android 17 QPR2.

**Voice Interaction, Contextual Search, Translation, and Intelligence Delegation**
round out the platform's assistant and per-user surface stack.
`VoiceInteractionManagerService` and `HotwordDetectionConnection` isolate hotword
and visual-query detection behind `DetectorSession` and `HotwordAudioStreamCopier`
pipes. `ContextualSearchManagerService` gates screenshot and `AssistStructure`
handoff behind ephemeral `CallbackToken`s. `TranslationManagerService` coordinates
`UiTranslationManager` view translation sessions. Seven
`AbstractMasterSystemService` subsystems delegate Smartspace, Content
Suggestions, Search UI, Music Recognition, System Captions, Text-to-Speech, and
Wallpaper Effects out of `system_server`.

The common thread across all these subsystems is Android's commitment to
**on-device intelligence with process isolation**. Every subsystem that touches
user data does so within carefully bounded processes, with explicit permission
gates, and with the system server mediating all cross-boundary communication.

### Key Source Files

| File | Path |
|------|------|
| AppFunctionManager | `frameworks/base/core/java/android/app/appfunctions/AppFunctionManager.java` |
| AppFunctionService | `frameworks/base/core/java/android/app/appfunctions/AppFunctionService.java` |
| AppFunctionManagerServiceImpl | `frameworks/base/services/appfunctions/java/com/android/server/appfunctions/AppFunctionManagerServiceImpl.java` |
| IAppFunctionManager.aidl | `frameworks/base/core/java/android/app/appfunctions/IAppFunctionManager.aidl` |
| IAppFunctionService.aidl | `frameworks/base/core/java/android/app/appfunctions/IAppFunctionService.aidl` |
| ComputerControlSession | `frameworks/base/core/java/android/companion/virtual/computercontrol/ComputerControlSession.java` |
| ComputerControlExtensions | `frameworks/base/libs/computercontrol/src/com/android/extensions/computercontrol/ComputerControlExtensions.java` |
| OnDeviceIntelligenceManager | `frameworks/base/packages/NeuralNetworks/framework/platform/java/android/app/ondeviceintelligence/OnDeviceIntelligenceManager.java` |
| OnDeviceSandboxedInferenceService | `frameworks/base/packages/NeuralNetworks/framework/platform/java/android/service/ondeviceintelligence/OnDeviceSandboxedInferenceService.java` |
| OnDeviceIntelligenceManagerService | `frameworks/base/packages/NeuralNetworks/service/platform/java/com/android/server/ondeviceintelligence/OnDeviceIntelligenceManagerService.java` |
| NNAPI IDevice | `packages/modules/NeuralNetworks/common/types/include/nnapi/IDevice.h` |
| NeuralNetworks.cpp | `packages/modules/NeuralNetworks/runtime/NeuralNetworks.cpp` |
| Manager.cpp (NNAPI) | `packages/modules/NeuralNetworks/runtime/Manager.cpp` |
| IsolatedTrainingService | `packages/modules/OnDevicePersonalization/federatedcompute/src/com/android/federatedcompute/services/training/IsolatedTrainingService.java` |
| ContentCaptureManager | `frameworks/base/core/java/android/view/contentcapture/ContentCaptureManager.java` |
| TextClassifierService | `frameworks/base/core/java/android/service/textclassifier/TextClassifierService.java` |
| AppPredictionManager | `frameworks/base/core/java/android/app/prediction/AppPredictionManager.java` |
| AppSearchManager | `packages/modules/AppSearch/framework/java/android/app/appsearch/AppSearchManager.java` |
| TopicsManager | `packages/modules/AdServices/adservices/framework/java/android/adservices/topics/TopicsManager.java` |
| ComputerControlSessionParams | `frameworks/base/core/java/android/companion/virtual/computercontrol/ComputerControlSessionParams.java` |
| InteractiveMirror | `frameworks/base/core/java/android/companion/virtual/computercontrol/InteractiveMirror.java` |
| ComputerControlSessionImpl | `frameworks/base/services/companion/java/com/android/server/companion/virtual/computercontrol/ComputerControlSessionImpl.java` |
| AppFunctionException | `frameworks/base/core/java/android/app/appfunctions/AppFunctionException.java` |
| AppInteractionAttribution | `frameworks/base/core/java/android/app/AppInteractionAttribution.java` |
| AppFunction (runtime) | `frameworks/base/core/java/android/app/appfunctions/AppFunction.java` |
| AppFunctionManagerService | `frameworks/base/services/appfunctions/java/com/android/server/appfunctions/AppFunctionManagerService.java` |
| SystemAppFunctionAllowlistReader | `frameworks/base/services/appfunctions/java/com/android/server/appfunctions/allowlist/SystemAppFunctionAllowlistReader.java` |
| MultiUserDynamicAppFunctionRegistry | `frameworks/base/services/appfunctions/java/com/android/server/appfunctions/dynamic/MultiUserDynamicAppFunctionRegistry.java` |
| `AppInteractionManager` | `frameworks/base/core/java/android/app/AppInteractionManager.java` |
| `AppInteractionManagerService` | `frameworks/base/services/appinteraction/java/com/android/server/appinteraction/AppInteractionManagerService.java` |
| `AppInteractionAccessService` | `frameworks/base/services/permission/java/com/android/server/permission/access/appinteraction/AppInteractionAccessService.kt` |
| `AppFunctionSafetyEvaluationHelper` | `frameworks/base/services/appfunctions/java/com/android/server/appfunctions/safety/AppFunctionSafetyEvaluationHelper.java` |
| `SafetyEvaluatorManagerService` | `frameworks/base/libs/safetyevaluator/services/com/android/server/safetyevaluator/SafetyEvaluatorManagerService.java` |
| `AllowlistManager` | `frameworks/base/core/java/android/os/allowlist/AllowlistManager.java` |
| `ExecuteAppFunctionRequest` | `frameworks/base/core/java/android/app/appfunctions/ExecuteAppFunctionRequest.java` |
| `ExecuteAppFunctionResponse` | `frameworks/base/core/java/android/app/appfunctions/ExecuteAppFunctionResponse.java` |
| `SafeOneTimeCallback` | `frameworks/base/core/java/android/app/appfunctions/SafeOneTimeExecuteAppFunctionCallback.java` |
| `RemoteServiceCallerImpl` | `frameworks/base/services/appfunctions/java/com/android/server/appfunctions/RemoteServiceCallerImpl.java` |
| `CallerValidatorImpl` | `frameworks/base/services/appfunctions/java/com/android/server/appfunctions/CallerValidatorImpl.java` |
| `MetadataSyncAdapter` | `frameworks/base/services/appfunctions/java/com/android/server/appfunctions/MetadataSyncAdapter.java` |
| `ComputerControlAccessibilityProxy` | `frameworks/base/services/companion/java/com/android/server/companion/virtual/computercontrol/ComputerControlAccessibilityProxy.java` |
| `ComputerControlPeripheralNotificationController` | `frameworks/base/services/companion/java/com/android/server/companion/virtual/computercontrol/ComputerControlPeripheralNotificationController.java` |
| `AllowlistManagerBackend` | `frameworks/base/services/companion/java/com/android/server/companion/virtual/computercontrol/allowlist/AllowlistManagerBackend.java` |
| Extension `ComputerControlSession` | `frameworks/base/libs/computercontrol/src/com/android/extensions/computercontrol/ComputerControlSession.java` |
| Extension `AutomatedPackageListener` | `frameworks/base/libs/computercontrol/src/com/android/extensions/computercontrol/AutomatedPackageListener.java` |
| `GatewaySession` | `frameworks/base/packages/NeuralNetworks/framework/platform/java/android/app/ondeviceintelligence/GatewaySession.java` |
| `ContentProtectionModel` | `frameworks/base/packages/NeuralNetworks/framework/platform/java/android/app/ondeviceintelligence/contentprotection/ContentProtectionModel.java` |
| `GenericDocument` | `packages/modules/AppSearch/framework/java/external/android/app/appsearch/GenericDocument.java` |
| `AppSearchImpl` | `packages/modules/AppSearch/service/java/com/android/server/appsearch/external/localstorage/AppSearchImpl.java` |
| `VmBackend` | `packages/modules/AppSearch/service/java/com/android/server/appsearch/isolated_storage_service/VmBackend.java` |
| `DataMigrationUtil` | `packages/modules/AppSearch/service/java/com/android/server/appsearch/isolated_storage_service/DataMigrationUtil.java` |
| `ContentCaptureService` | `frameworks/base/core/java/android/service/contentcapture/ContentCaptureService.java` |
| `CustomAudienceManager` | `packages/modules/AdServices/adservices/framework/java/android/adservices/customaudience/CustomAudienceManager.java` |
| `TopicsServiceImpl` | `packages/modules/AdServices/adservices/service-core/java/com/android/adservices/service/topics/TopicsServiceImpl.java` |
| `Manager.h` (NNAPI) | `packages/modules/NeuralNetworks/runtime/Manager.h` |
| `IDevice.h` (NNAPI HAL) | `packages/modules/NeuralNetworks/common/types/include/nnapi/IDevice.h` |
| `FederatedComputeJobManager` | `packages/modules/OnDevicePersonalization/federatedcompute/src/com/android/federatedcompute/services/scheduling/` |
| `AiSealManager` | `frameworks/base/core/java/android/aiseal/AiSealManager.java` |
| `DonateMemoryBufferRequest` | `frameworks/base/core/java/android/aiseal/DonateMemoryBufferRequest.java` |
| `IAiSealHostService.aidl` | `frameworks/base/core/java/android/aiseal/IAiSealHostService.aidl` |
| `AiSealException` | `frameworks/base/core/java/android/aiseal/AiSealException.java` |
| `aiseal.aconfig` | `frameworks/base/core/java/android/aiseal/aiseal.aconfig` |
| `AiSealSystemService` | `frameworks/base/services/aiseal/java/com/android/server/aiseal/AiSealSystemService.java` |
| AiSeal host service (Rust) | `frameworks/native/services/aisealhostservice/src/main.rs` |
| AiSeal memory sharing (Rust) | `frameworks/native/services/aisealhostservice/src/memory.rs` |
| AiSeal config (`protected_vm`) | `frameworks/native/services/aisealhostservice/src/config.rs` |
| `IAiSealInternalService.aidl` | `frameworks/native/services/aisealhostservice/aidl/com/android/internal/aiseal/IAiSealInternalService.aidl` |
| `IAiSealSystemInternalService.aidl` | `frameworks/native/services/aisealhostservice/aidl/com/android/internal/aiseal/IAiSealSystemInternalService.aidl` |
| `aisealhostservice.rc` | `frameworks/native/services/aisealhostservice/aisealhostservice.rc` |
| `ContextUnderstanderService` (framework) | `frameworks/base/core/java/android/service/personalcontext/understander/ContextUnderstanderService.java` |
| `PersonalContextManagerService` | `frameworks/base/services/core/java/com/android/server/personalcontext/PersonalContextManagerService.java` |
| `AppBinderService` (PersonalContext) | `frameworks/base/services/core/java/com/android/server/personalcontext/AppBinderService.java` |
| `AttributionHandlerService` | `frameworks/base/core/java/android/service/personalcontext/attribution/AttributionHandlerService.java` |
| `PccSandboxManagerService` | `frameworks/base/services/core/java/com/android/server/privatecompute/PccSandboxManagerService.java` |
| `PccSandboxManagerServiceImpl` | `frameworks/base/services/core/java/com/android/server/privatecompute/PccSandboxManagerServiceImpl.java` |
| `AuditLogDatabaseManager` | `frameworks/base/services/core/java/com/android/server/privatecompute/AuditLogDatabaseManager.java` |
| `EgressReceiverService` | `frameworks/base/core/java/android/app/privatecompute/EgressReceiverService.java` |
| `DataMigrationToPccService` | `frameworks/base/core/java/android/app/privatecompute/DataMigrationToPccService.java` |
| `ContentCaptureProcessingService` | `frameworks/base/services/contentcapture/java/com/android/server/contentcapture/processing/ContentCaptureProcessingService.java` |
| `ContentSafetyManager` | `frameworks/base/core/java/android/app/contentsafety/ContentSafetyManager.java` |
| `ContentSafetyManagerService` | `frameworks/base/services/core/java/com/android/server/contentsafety/ContentSafetyManagerService.java` |
| `VoiceInteractionManagerService` | `frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/VoiceInteractionManagerService.java` |
| `VoiceInteractionManagerServiceImpl` | `frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/VoiceInteractionManagerServiceImpl.java` |
| `HotwordDetectionConnection` | `frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/HotwordDetectionConnection.java` |
| `DetectorSession` | `frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/DetectorSession.java` |
| `DspTrustedHotwordDetectorSession` | `frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/DspTrustedHotwordDetectorSession.java` |
| `SoftwareTrustedHotwordDetectorSession` | `frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/SoftwareTrustedHotwordDetectorSession.java` |
| `VisualQueryDetectorSession` | `frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/VisualQueryDetectorSession.java` |
| `HotwordAudioStreamCopier` | `frameworks/base/services/voiceinteraction/java/com/android/server/voiceinteraction/HotwordAudioStreamCopier.java` |
| `ContextualSearchManager` | `frameworks/base/core/java/android/app/contextualsearch/ContextualSearchManager.java` |
| `ContextualSearchManagerService` | `frameworks/base/services/contextualsearch/java/com/android/server/contextualsearch/ContextualSearchManagerService.java` |
| `CallbackToken` | `frameworks/base/core/java/android/app/contextualsearch/CallbackToken.java` |
| `TranslationManagerService` | `frameworks/base/services/translation/java/com/android/server/translation/TranslationManagerService.java` |
| `TranslationManagerServiceImpl` | `frameworks/base/services/translation/java/com/android/server/translation/TranslationManagerServiceImpl.java` |
| `RemoteTranslationService` | `frameworks/base/services/translation/java/com/android/server/translation/RemoteTranslationService.java` |
| `UiTranslationManager` | `frameworks/base/core/java/android/view/translation/UiTranslationManager.java` |
| `AbstractMasterSystemService` | `frameworks/base/services/core/java/com/android/server/infra/AbstractMasterSystemService.java` |
| `SmartspaceManagerService` | `frameworks/base/services/smartspace/java/com/android/server/smartspace/SmartspaceManagerService.java` |
| `ContentSuggestionsManagerService` | `frameworks/base/services/contentsuggestions/java/com/android/server/contentsuggestions/ContentSuggestionsManagerService.java` |
| `SearchUiManagerService` | `frameworks/base/services/searchui/java/com/android/server/searchui/SearchUiManagerService.java` |
| `MusicRecognitionManagerService` | `frameworks/base/services/musicrecognition/java/com/android/server/musicrecognition/MusicRecognitionManagerService.java` |
| `SystemCaptionsManagerService` | `frameworks/base/services/systemcaptions/java/com/android/server/systemcaptions/SystemCaptionsManagerService.java` |
| `TextToSpeechManagerService` | `frameworks/base/services/texttospeech/java/com/android/server/texttospeech/TextToSpeechManagerService.java` |
| `WallpaperEffectsGenerationManagerService` | `frameworks/base/services/wallpapereffectsgeneration/java/com/android/server/wallpapereffectsgeneration/WallpaperEffectsGenerationManagerService.java` |
| `FileService` | `frameworks/base/services/files/java/com/android/server/files/FileService.java` |
| `InstalldProcessor` | `frameworks/base/services/files/java/com/android/server/files/InstalldProcessor.java` |

### Glossary of Key Terms

| Term | Definition |
|------|-----------|
| **Agent** | An AI-powered app that orchestrates other apps (e.g., an assistant) |
| **Target** | An app that exposes functionality via AppFunctionService |
| **Function Identifier** | A unique string identifying an app function within a package |
| **GenericDocument** | AppSearch's universal document type, used as wire format for AppFunctions |
| **Feature** | An ML model capability in OnDeviceIntelligence (e.g., text generation) |
| **Epoch** | A time period in the Topics API (~1 week) during which topic data is collected |
| **Custom Audience** | A user interest group in FLEDGE/Protected Audiences |
| **Trusted Display** | A virtual display that allows input injection (Computer Control) |
| **Isolated Process** | An Android process with no network, storage, or content provider access |
| **Feature Level** | NNAPI version identifier indicating supported operations |
| **Burst Execution** | NNAPI mechanism for repeated inference with the same compiled model |
| **Stability Signal** | Computer Control notification that the UI has settled |
| **Access Flags** | Bitmask tracking how AppFunction access was granted/denied |
| **Allowlist** | Set of signed packages permitted to be AppFunction agents, served by the platform `AllowlistManager` |
| **Secure Aggregation** | Cryptographic protocol that aggregates updates without revealing individuals |
| **Differential Privacy** | Mathematical guarantee that individual contributions are obscured by noise |
