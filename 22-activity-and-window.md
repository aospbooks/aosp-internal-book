# Chapter 22: Activity and Window Management Overview

The Activity and Window Management subsystem is the beating heart of
the Android user experience. Every tap that launches an app passes through the intricate machinery of
`ActivityManagerService` (AMS), `ActivityTaskManagerService` (ATMS), and
`WindowManagerService` (WMS). So does every swipe that switches tasks, every
split-screen arrangement, and every floating picture-in-picture window.
Together these three services run inside `system_server`. They manage the full
lifecycle of activities, the hierarchy of tasks and windows, and the scheduling
of process priorities. They also manage the choreography of visual transitions
that the user sees on screen.

This chapter provides a comprehensive architectural overview. We will trace
real code paths through the AOSP source. We will examine class hierarchies with
Mermaid diagrams. We will also dissect the data structures that underpin every
visible interaction on Android. Chapters 23 and 24 will dive deeper into the Window
System internals and the Display/Compositor pipeline respectively; here we
establish the foundations.

---

## 22.1 AMS and ATMS Architecture

### 22.1.1 Historical Context: The Great Split

Before Android 10 (API 29), `ActivityManagerService` was a single monolithic
class. It was responsible for *everything*: process management, activity
lifecycle, task management, broadcast dispatch, service binding, content
provider tracking, and OOM adjustment. The file had grown to be one of
the most complex classes in all of AOSP.

Starting with Android 10, the AOSP team extracted activity-related and
task-related logic into a new service: `ActivityTaskManagerService`. This
separation reflects a fundamental architectural distinction:

- **AMS** (`com.android.server.am.ActivityManagerService`) -- Manages
  *processes*: lifecycle, priority (OOM adj), broadcasts, services, content
  providers, instrumentation, and the LRU process list.

- **ATMS** (`com.android.server.wm.ActivityTaskManagerService`) -- Manages
  *activities and tasks*: the startActivity pipeline, task stacks, activity
  lifecycle transitions, recents, lock task mode, and multi-window
  configuration.

Note the package difference: AMS lives in `com.android.server.am` while ATMS
lives in `com.android.server.wm` (window manager). This reflects how tightly
activities and windows are coupled -- ATMS was moved into the WM package to
share the same lock and reduce cross-lock contention.

### 22.1.2 Class Declaration and Inheritance

```java
// frameworks/base/services/core/java/com/android/server/am/ActivityManagerService.java, line 639
public class ActivityManagerService extends IActivityManager.Stub
        implements Watchdog.Monitor, BatteryStatsImpl.BatteryCallback,
                   ActivityManagerGlobalLock, OomAdjuster.HostingTypeProvider {
```

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityTaskManagerService.java, line 351
public class ActivityTaskManagerService extends IActivityTaskManager.Stub {
```

Both extend their respective AIDL Stub classes, meaning they handle Binder IPC
calls from client apps. AMS additionally implements `Watchdog.Monitor` (to
detect system hangs), `BatteryStatsImpl.BatteryCallback` (for power
tracking), and `OomAdjuster.HostingTypeProvider` (supplying hosting-type
strings to the OOM adjuster).

### 22.1.3 The Two-Lock Architecture

AMS and ATMS use different global locks, which is a critical design decision
for concurrency:

```java
// In AMS (line 834):
final ActivityManagerGlobalLock mGlobalLock = ActivityManagerService.this;

// The process-specific lock (line 872):
final ActivityManagerGlobalLock mProcLock = ENABLE_PROC_LOCK
        ? new ActivityManagerProcLock() : mGlobalLock;
```

```java
// In ATMS:
final WindowManagerGlobalLock mGlobalLock = new WindowManagerGlobalLock();
```

ATMS shares its `WindowManagerGlobalLock` with WMS. This means that activity
operations and window operations are serialized under the same lock. This is a
deliberate choice. This is because activities and windows are so tightly coupled that they
almost always need to be modified together.

AMS, on the other hand, has its own `ActivityManagerGlobalLock` plus a
separate `mProcLock` for process-specific operations. The lock ordering
convention documented in the source specifies:

1. `mGlobalLock` (AMS) -- acquired first
2. `mProcLock` -- acquired second if needed
3. Other internal locks

The naming convention for methods reflects this:

- `-LOSP` -- Locked with any Of global am Service or Process lock
- `-LSP` -- Locked with both Service and Process lock
- `-Locked` -- Locked with global AM service lock alone
- `-LPr` -- Locked with Process lock alone

### 22.1.4 Key Fields in AMS

```java
// frameworks/base/services/core/java/com/android/server/am/ActivityManagerService.java
private CachedAppOptimizer mCachedAppOptimizer;  // line 791 - freezer/compaction
OomAdjuster mOomAdjuster;                          // line 792 - OOM adjustment engine
ProcessStateController mProcessStateController;    // line 794 - owns the OomAdjuster
public final IntentFirewall mIntentFirewall;       // line 825 - intent filtering
private MemoryLimiter mMemoryLimiter;              // line 827 - cgroup memory limits
private MemoryBudgetService mMemoryBudgetService;  // line 828 - dynamic memory budgets
private BroadcastQueue mBroadcastQueue;            // line 887 - broadcast dispatch
BroadcastController mBroadcastController;          // line 891 - broadcast management
```

In Android 17 the OOM adjustment machinery was moved out of the `am` package
into a new `com.android.server.am.psc` (Process State Controller) sub-package.
AMS no longer constructs an `OomAdjuster` directly; instead it builds a
`ProcessStateController` and obtains the adjuster from it
(`ActivityManagerService.java`, lines 2796-2805). Section 22.7 covers this new
package in detail.

Important timing constants defined in AMS:

```java
// line 686: How long before a started process must attach
static final int PROC_START_TIMEOUT = 10 * 1000 * Build.HW_TIMEOUT_MULTIPLIER;

// line 689: How long for bindApplication to complete before ANR
static final int BIND_APPLICATION_TIMEOUT = 15 * 1000 * Build.HW_TIMEOUT_MULTIPLIER;

// line 693: Delay before killing an unused app zygote
static final int KILL_APP_ZYGOTE_DELAY_MS = 5 * 1000;

// line 702-703: Broadcast timeouts
static final int BROADCAST_FG_TIMEOUT = 10 * 1000 * Build.HW_TIMEOUT_MULTIPLIER;
static final int BROADCAST_BG_TIMEOUT = 60 * 1000 * Build.HW_TIMEOUT_MULTIPLIER;
```

### 22.1.5 Key Fields in ATMS

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityTaskManagerService.java
ActivityTaskSupervisor mTaskSupervisor;              // line 438
ActivityClientController mActivityClientController;  // line 440
RootWindowContainer mRootWindowContainer;            // line 442
WindowManagerService mWindowManager;                 // line 443

// Process tracking
final ProcessMap<WindowProcessController> mProcessNames = new ProcessMap<>();
final WindowProcessControllerMap mProcessMap = new WindowProcessControllerMap();
volatile WindowProcessController mHomeProcess;
volatile WindowProcessController mTopApp;
```

ATMS also manages app switching policy:

```java
private volatile int mAppSwitchesState = APP_SWITCH_ALLOW;
static final int APP_SWITCH_DISALLOW = 0;
static final int APP_SWITCH_FG_ONLY = 1;
static final int APP_SWITCH_ALLOW = 2;
```

### 22.1.6 AMS-ATMS Relationship Diagram

```mermaid
graph TB
    subgraph "system_server Process"
        subgraph "ActivityManagerService (am package)"
            AMS["AMS<br/>IActivityManager.Stub"]
            ProcList["ProcessList"]
            ProcRecord["ProcessRecord"]
            OomAdj["OomAdjuster"]
            BroadcastQ["BroadcastQueue"]
            ActiveSvc["ActiveServices"]
            AMS --> ProcList
            AMS --> OomAdj
            AMS --> BroadcastQ
            AMS --> ActiveSvc
            ProcList --> ProcRecord
        end

        subgraph "ActivityTaskManagerService (wm package)"
            ATMS["ATMS<br/>IActivityTaskManager.Stub"]
            Supervisor["ActivityTaskSupervisor"]
            StartController["ActivityStartController"]
            Starter["ActivityStarter"]
            RWC["RootWindowContainer"]
            RecentT["RecentTasks"]
            TransCtrl["TransitionController<br/>(via WindowOrganizerController)"]
            ATMS --> Supervisor
            ATMS --> StartController
            StartController --> Starter
            ATMS --> RWC
            ATMS --> RecentT
            ATMS --> TransCtrl
        end

        subgraph "WindowManagerService (wm package)"
            WMS["WMS<br/>IWindowManager.Stub"]
            SurfacePlacer["WindowSurfacePlacer"]
            WMS --> SurfacePlacer
        end

        AMS -.->|"mActivityTaskManager"| ATMS
        ATMS -.->|"mWindowManager"| WMS
        ATMS ---|"shares mGlobalLock"| WMS
    end

    App["App Process"] -->|"Binder IPC"| AMS
    App -->|"Binder IPC"| ATMS
    App -->|"Binder IPC"| WMS

    style AMS fill:#e1f5fe
    style ATMS fill:#fff3e0
    style WMS fill:#e8f5e9
```

### 22.1.7 Responsibilities Matrix

| Responsibility | AMS | ATMS | WMS |
|----------------|:---:|:----:|:---:|
| Process start/stop | X | | |
| OOM adj computation | X | | |
| Broadcast dispatch | X | | |
| Service binding | X | | |
| Content provider tracking | X | | |
| Activity start pipeline | | X | |
| Task management | | X | |
| Recents list | | X | |
| Activity lifecycle callbacks | | X | |
| Lock task mode | | X | |
| Window add/remove | | | X |
| Window layout/positioning | | | X |
| Surface management | | | X |
| Input dispatch configuration | | | X |
| Display management | | | X |
| Activity visibility | | X | X |
| Configuration changes | | X | X |

### 22.1.8 The WindowManagerGlobalLock

The shared lock between ATMS and WMS deserves special attention. When ATMS
was created, the engineers chose to have it share the WM lock rather than
maintain a separate lock. This design means:

1. **Activity state changes and window state changes are atomic.** When an
   activity transitions to RESUMED, the corresponding window visibility
   update happens under the same lock acquisition.

2. **No lock-ordering deadlocks between ATMS and WMS** -- Since they share
   the same lock, there is no possibility of A-holds-lock1-waiting-for-lock2
   while B-holds-lock2-waiting-for-lock1.

3. **Reduced concurrency** -- The downside is that activity operations and
   window operations cannot proceed in parallel. This is mitigated by keeping
   critical sections short and performing heavy work (like surface
   transactions) outside the lock.

The `WindowManagerThreadPriorityBooster` ensures that threads holding the WM
lock get a temporary priority boost to reduce priority inversion.

---

## 22.2 Activity Lifecycle from the Framework Perspective

### 22.2.1 The ActivityRecord State Machine

Every running activity is represented server-side by an `ActivityRecord`
instance. The lifecycle states are defined as an enum:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityRecord.java, line 565
enum State {
    INITIALIZING,
    STARTED,
    RESUMED,
    PAUSING,
    PAUSED,
    STOPPING,
    STOPPED,
    FINISHING,
    DESTROYING,
    DESTROYED,
    RESTARTING_PROCESS
}
```

These states map to -- but are not identical to -- the client-side Activity
lifecycle callbacks. The server drives the client through these states via
the `ClientLifecycleManager` and `ClientTransaction` mechanism.

```mermaid
stateDiagram-v2
    [*] --> INITIALIZING: ActivityRecord created
    INITIALIZING --> STARTED: onCreate + onStart
    STARTED --> RESUMED: onResume
    RESUMED --> PAUSING: pause requested
    PAUSING --> PAUSED: onPause complete
    PAUSED --> STOPPING: stop requested
    PAUSED --> RESUMED: resume again
    STOPPING --> STOPPED: onStop complete
    STOPPED --> STARTED: restart - onRestart + onStart
    STOPPED --> FINISHING: finish called
    PAUSED --> FINISHING: finish while paused
    RESUMED --> FINISHING: finish while resumed
    FINISHING --> DESTROYING: cleanup begins
    DESTROYING --> DESTROYED: onDestroy complete
    DESTROYED --> [*]: ActivityRecord removed
    STOPPED --> RESTARTING_PROCESS: process died
    PAUSED --> RESTARTING_PROCESS: process died
    RESTARTING_PROCESS --> INITIALIZING: process restarted
```

### 22.2.2 ActivityRecord Key Fields

The `ActivityRecord` class (declared at line 375) extends `WindowToken`,
making it simultaneously an activity representation and a window container:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityRecord.java, line 375
final class ActivityRecord extends WindowToken {
```

Key fields include:

```java
// Identity and configuration
final ActivityTaskManagerService mAtmService;
final ActivityInfo info;                       // from AndroidManifest
final int mUserId;
final String packageName;
final ComponentName mActivityComponent;
final Intent intent;
final String processName;
final String taskAffinity;

// State tracking
WindowProcessController app;                   // hosting process
private State mState;                          // current lifecycle state
private Task task;                             // containing task

// Result handling
ActivityRecord resultTo;
final String resultWho;
final int requestCode;

// Lifecycle flags
boolean finishing;
int launchMode;
```

Timeout constants that protect against hung applications:

```java
// line 413: Pause must complete within 500ms
private static final int PAUSE_TIMEOUT = 500;

// line 422: Stop must complete within 11s
static final int STOP_TIMEOUT = 11 * 1000;

// line 426: Destroy must complete within 10s
private static final int DESTROY_TIMEOUT = 10 * 1000;
```

### 22.2.3 The startActivity() Flow

When an app calls `startActivity()`, the request travels through multiple
layers before an activity actually appears on screen. Here is the complete
flow:

```mermaid
sequenceDiagram
    participant App as App Process
    participant Inst as Instrumentation
    participant ATMS as ActivityTaskManagerService
    participant ASC as ActivityStartController
    participant AS as ActivityStarter
    participant RWC as RootWindowContainer
    participant Task
    participant WMS as WindowManagerService

    App->>Inst: startActivity(intent)
    Inst->>ATMS: startActivity() [Binder IPC]
    Note over ATMS: startActivity() delegates to<br/>startActivityAsUser()
    ATMS->>ATMS: startActivityAsUser()<br/>validate caller, resolve user
    ATMS->>ASC: getActivityStartController()<br/>.obtainStarter()
    ASC->>AS: obtain() from pool
    Note over AS: Configure via builder:<br/>setCaller, setIntent,<br/>setResultTo, etc.
    AS->>AS: execute()
    Note over AS: Acquire mGlobalLock
    AS->>AS: executeRequest()
    Note over AS: Validate caller<br/>Check permissions<br/>Resolve activity info<br/>Check interceptors
    AS->>AS: startActivityInner()
    Note over AS: computeLaunchingTaskFlags()<br/>computeTargetTask()<br/>computeLaunchParams()
    AS->>AS: isAllowedToStart()
    alt New Task
        AS->>AS: setNewTask()
    else Existing Task
        AS->>AS: recycleTask() or<br/>addOrReparentStartingActivity()
    end
    AS->>RWC: resumeFocusedTasksTopActivities()
    RWC->>Task: resumeTopActivityUncheckedLocked()
    Task->>Task: Pause current activity
    Task->>App: schedulePauseActivity() [via ClientTransaction]
    App-->>Task: activityPaused()
    Task->>Task: resumeTopActivityInnerLocked()
    alt Process exists
        Task->>App: scheduleTransaction(LaunchActivityItem)
    else Process not started
        Task->>ATMS: startProcessAsync()
        Note over ATMS: Fork via Zygote<br/>(see Section 22.7)
    end
    App->>App: handleLaunchActivity()
    App->>App: onCreate(), onStart(), onResume()
    App->>WMS: addWindow() [via Session]
    WMS->>WMS: Create WindowState<br/>Assign layer<br/>Create Surface
    App-->>ATMS: activityResumed()
```

### 22.2.4 Inside execute()

The `ActivityStarter.execute()` method (line 872) is the main entry point.
Let us trace its logic:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityStarter.java, line 872
int execute() {
    // ...
    try {
        onExecutionStarted();

        // Validate intent
        if (mRequest.intent != null) {
            if (mRequest.intent.hasFileDescriptors()) {
                throw new IllegalArgumentException("File descriptors passed in Intent");
            }
        }

        // Notify metrics logger of impending launch
        final LaunchingState launchingState;
        synchronized (mService.mGlobalLock) {
            final ActivityRecord caller = ActivityRecord.forTokenLocked(mRequest.resultTo);
            launchingState = mSupervisor.getActivityMetricsLogger()
                    .notifyActivityLaunching(mRequest.intent, caller, callingUid);
        }

        // Resolve activity if not already done
        if (mRequest.activityInfo == null) {
            mRequest.resolveActivity(mSupervisor);
        }

        int res = START_CANCELED;
        synchronized (mService.mGlobalLock) {
            // Check for global config changes
            // ...

            res = resolveToHeavyWeightSwitcherIfNeeded();
            if (res != START_SUCCESS) {
                return res;
            }

            res = executeRequest(mRequest);  // the real work
        }
        // ...
    }
}
```

### 22.2.5 Inside executeRequest()

The `executeRequest()` method (line 1132) performs extensive validation:

1. **Caller validation**: Resolves the calling `WindowProcessController` and
   extracts PID/UID.

2. **Intent resolution**: Checks if the target component exists. If not,
   checks for archived apps.

3. **Permission checks**: Delegates to
   `ActivityTaskSupervisor.checkStartAnyActivityPermission()`.

4. **Activity interceptors** (various lines): A chain of
   `ActivityInterceptorCallback` instances can redirect or block the launch.
   These include the permissions review interceptor, the suspended-package
   interceptor, and others.

5. **Background Activity Launch (BAL) check**: Determines whether a
   background app is allowed to start an activity. The `BalVerdict` object
   encapsulates this decision.

6. **ActivityRecord creation**: A new `ActivityRecord` is constructed with
   all the resolved information.

7. **Delegation to `startActivityUnchecked()`** which calls
   `startActivityInner()`.

### 22.2.6 Inside startActivityInner()

This is the core method (line 2062) where the actual task targeting happens:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityStarter.java, line 2062
int startActivityInner(final ActivityRecord r, ActivityRecord sourceRecord,
        IVoiceInteractionSession voiceSession, IVoiceInteractor voiceInteractor,
        int startFlags, ActivityOptions options, Task inTask,
        TaskFragment inTaskFragment, BalVerdict balVerdict,
        NeededUriGrants intentGrants, int realCallingUid) {

    setInitialState(r, options, inTask, inTaskFragment, startFlags,
            sourceRecord, voiceSession, voiceInteractor, balVerdict, realCallingUid);

    computeLaunchingTaskFlags();   // resolve FLAG_ACTIVITY_NEW_TASK, etc.
    mIntent.setFlags(mLaunchFlags);

    final Task reusedTask = resolveReusableTask(includeLaunchedFromBubble);
    final Task targetTask = reusedTask != null ? reusedTask : computeTargetTask();
    final boolean newTask = targetTask == null;
    // ...
```

The method then follows this decision tree:

#### `startActivityInner()` Task Decision Tree

```mermaid
flowchart TD
    Start["startActivityInner()"] --> SetInit["setInitialState()"]
    SetInit --> CompFlags["computeLaunchingTaskFlags()"]
    CompFlags --> Resolve["resolveReusableTask()"]
    Resolve --> CompTarget["computeTargetTask()"]
    CompTarget --> CheckNew{New Task?}

    CheckNew -->|Yes| SetNewTask["setNewTask()<br/>Create Task"]
    CheckNew -->|No| CheckTop{"targetTaskTop<br/>exists?"}

    CheckTop -->|Yes| Recycle["recycleTask()<br/>Reuse existing task"]
    CheckTop -->|No| AddToTask["mAddingToTask = true"]

    SetNewTask --> CheckResume{mDoResume?}
    Recycle --> CheckResume
    AddToTask --> CheckResume

    CheckResume -->|Yes| MoveFront["moveToFront()<br/>if allowed"]
    CheckResume -->|No| Done["Return result"]

    MoveFront --> ResumeTop["resumeFocusedTasksTopActivities()"]
    ResumeTop --> Done
```

### 22.2.7 The Lifecycle Callback Mechanism

Android uses a transactional model to deliver lifecycle callbacks to client
apps. The `ClientLifecycleManager` in ATMS creates `ClientTransaction`
objects that bundle lifecycle state requests:

```mermaid
sequenceDiagram
    participant ATMS
    participant CLM as ClientLifecycleManager
    participant CT as ClientTransaction
    participant AT as ApplicationThread (in App)
    participant AH as ActivityThread.H (Handler)

    ATMS->>CLM: scheduleTransaction()
    CLM->>CT: new ClientTransaction(client)
    CLM->>CT: addTransactionItem(LaunchActivityItem)
    CLM->>CT: addTransactionItem(ResumeActivityItem)
    CT->>AT: schedule() [Binder oneway]
    AT->>AH: sendMessage(EXECUTE_TRANSACTION)
    AH->>AH: handleMessage()
    Note over AH: TransactionExecutor.execute()
    AH->>AH: executeTransactionItems()
    Note over AH: calls Activity.onCreate,<br/>onStart, onResume
```

The transaction executor calculates the shortest path through the lifecycle
state machine. For example, if the current state is STOPPED and the requested
state is RESUMED, it will automatically execute onRestart -> onStart ->
onResume.

---

## 22.3 Task and ActivityRecord Hierarchy

### 22.3.1 The WindowContainer Hierarchy

The entire window/activity hierarchy in Android is built on a single base
class: `WindowContainer`. Understanding this hierarchy is essential for
understanding how the system manages windows, tasks, and displays.

```java
// frameworks/base/services/core/java/com/android/server/wm/WindowContainer.java, line 124
class WindowContainer<E extends WindowContainer> extends ConfigurationContainer<E>
        implements Comparable<WindowContainer>, Animatable, Identifiable {
```

`WindowContainer` provides:

- A parent-child tree structure (`mParent`, `mChildren`)
- Configuration propagation (screen size, orientation, etc.)
- Animation support
- Z-ordering via `Comparable<WindowContainer>`
- Surface management (each container can own a SurfaceControl)

### 22.3.2 The Complete Hierarchy

```mermaid
classDiagram
    class WindowContainer~E~ {
        +WindowContainer mParent
        +WindowList~E~ mChildren
        +SurfaceControl mSurfaceControl
        +addChild()
        +removeChild()
        +getParent()
        +compareTo()
    }

    class RootWindowContainer {
        -DisplayContent[] displays
        +resumeFocusedTasksTopActivities()
        +ensureActivitiesVisible()
    }

    class DisplayContent {
        +DisplayInfo mDisplayInfo
        +DisplayPolicy mDisplayPolicy
        +InputMonitor mInputMonitor
        +getDefaultTaskDisplayArea()
    }

    class DisplayArea~T~ {
        +Type mType
        +String mName
    }

    class TaskDisplayArea {
        +Task[] rootTasks
        +getFocusedRootTask()
        +getRootTaskAbove()
    }

    class Task {
        +int mTaskId
        +String affinity
        +Intent intent
        +ActivityRecord[] activities
        +getRootActivity()
        +getTopNonFinishingActivity()
        +moveToFront()
    }

    class TaskFragment {
        +int mTaskFragmentOrganizerUid
        +Task getTask()
    }

    class ActivityRecord {
        +ActivityInfo info
        +State mState
        +ComponentName mActivityComponent
        +WindowProcessController app
        +Task task
    }

    class WindowToken {
        +IBinder token
        +int windowType
    }

    class WindowState {
        +IWindow mClient
        +WindowManager.LayoutParams mAttrs
        +SurfaceControl mSurfaceControl
        +WindowFrames mWindowFrames
    }

    WindowContainer <|-- RootWindowContainer
    WindowContainer <|-- DisplayArea
    DisplayArea <|-- DisplayContent
    DisplayArea <|-- TaskDisplayArea
    WindowContainer <|-- TaskFragment
    TaskFragment <|-- Task
    WindowContainer <|-- WindowToken
    WindowToken <|-- ActivityRecord
    WindowContainer <|-- WindowState

    RootWindowContainer o-- DisplayContent : contains
    DisplayContent o-- DisplayArea : contains
    TaskDisplayArea o-- Task : contains root tasks
    Task o-- TaskFragment : may contain
    Task o-- ActivityRecord : contains
    TaskFragment o-- ActivityRecord : contains
    ActivityRecord o-- WindowState : contains (windows)
```

### 22.3.3 Hierarchy in Practice

In a real running system, the hierarchy typically looks like this:

```mermaid
graph TB
    Root["RootWindowContainer"]
    DC0["DisplayContent<br/>(Display 0 - default)"]
    Root --> DC0

    subgraph "Display 0"
        DA_Below["DisplayArea<br/>(below tasks)"]
        TDA["TaskDisplayArea<br/>(DefaultTaskDisplayArea)"]
        DA_Above["DisplayArea<br/>(above tasks)"]

        DC0 --> DA_Below
        DC0 --> TDA
        DC0 --> DA_Above

        subgraph "Task Display Area"
            Home["Task (Home)<br/>id=1"]
            Recent["Task (Recents)<br/>id=2"]
            AppTask["Task (App)<br/>id=42"]

            TDA --> Home
            TDA --> Recent
            TDA --> AppTask

            subgraph "App Task 42"
                AR1["ActivityRecord<br/>MainActivity"]
                AR2["ActivityRecord<br/>DetailActivity"]
                AppTask --> AR1
                AppTask --> AR2

                subgraph "MainActivity Windows"
                    WS1["WindowState<br/>(main window)"]
                    WS2["WindowState<br/>(popup/dialog)"]
                    AR1 --> WS1
                    AR1 --> WS2
                end
            end
        end

        subgraph "Above Tasks"
            SB["WindowToken<br/>(StatusBar)"]
            NB["WindowToken<br/>(NavigationBar)"]
            DA_Above --> SB
            DA_Above --> NB
        end
    end
```

### 22.3.4 Task (Back Stack) Internals

The `Task` class (line 211) extends `TaskFragment`:

```java
// frameworks/base/services/core/java/com/android/server/wm/Task.java, line 211
class Task extends TaskFragment {
```

And `TaskFragment` extends `WindowContainer`:

```java
// frameworks/base/services/core/java/com/android/server/wm/TaskFragment.java, line 124
class TaskFragment extends WindowContainer<WindowContainer> {
```

Key Task attributes:

| Field | Purpose |
|-------|---------|
| `mTaskId` | Unique identifier for the task |
| `affinity` | Task affinity from AndroidManifest |
| `rootAffinity` | The affinity of the root activity at creation |
| `intent` | The original intent that started the task (read via `getBaseIntent()`) |
| `mCallingUid` | UID that created this task |
| `mResizeMode` | How this task can be resized |

Tasks also have a reparenting system with three modes:

```java
// frameworks/base/services/core/java/com/android/server/wm/Task.java, lines 275-279
static final int REPARENT_MOVE_ROOT_TASK_TO_FRONT = 0;
static final int REPARENT_KEEP_ROOT_TASK_AT_FRONT = 1;
static final int REPARENT_LEAVE_ROOT_TASK_IN_PLACE = 2;
```

### 22.3.5 ActivityRecord as a WindowToken

A key architectural insight is that `ActivityRecord` extends `WindowToken`:

```java
// frameworks/base/services/core/java/com/android/server/wm/WindowToken.java, line 69
class WindowToken extends WindowContainer<WindowState> {

// frameworks/base/services/core/java/com/android/server/wm/ActivityRecord.java, line 375
final class ActivityRecord extends WindowToken {
```

This means an `ActivityRecord` *is* a `WindowToken`, and directly contains
`WindowState` children. When an app creates windows (via `WindowManager.addView()`),
those windows become children of the activity's `WindowToken`.

This design elegantly unifies the activity and window hierarchies. When an
activity is removed, all its windows are automatically cleaned up because they
are children in the container tree.

### 22.3.6 WindowState Core Fields

```java
// frameworks/base/services/core/java/com/android/server/wm/WindowState.java, line 289
class WindowState extends WindowContainer<WindowState>
        implements WindowManagerPolicy.WindowState, InsetsControlTarget, InputTarget {
```

A `WindowState` extends `WindowContainer<WindowState>`, meaning windows can
have sub-windows (like popup menus or dialog overlays).

Key fields of `WindowState`:

- `mClient` -- The `IWindow` Binder proxy back to the client process
- `mAttrs` -- `WindowManager.LayoutParams` defining type, flags, size
- `mToken` -- The `WindowToken` this window belongs to
- `mActivityRecord` -- The activity this window is part of (may be null for
  system windows)
- `mSurfaceControl` -- The SurfaceFlinger surface for rendering
- `mWindowFrames` -- A `WindowFrames` holding the computed screen-coordinate
  rectangles (`mFrame`, `mCompatFrame`, `mRelFrame`), read via `getFrame()`
- `mSession` -- The `Session` (per-process connection to WMS)
- `mWinAnimator` -- The animation controller for this window

### 22.3.7 DisplayContent and Display Areas

```java
// frameworks/base/services/core/java/com/android/server/wm/DisplayContent.java, line 306
class DisplayContent extends RootDisplayArea
        implements WindowManagerPolicy.DisplayContentInfo {
```

Each physical or virtual display is represented by a `DisplayContent`. It
contains a hierarchy of `DisplayArea` objects that organize windows into
layers:

```mermaid
graph TB
    DC["DisplayContent<br/>(RootDisplayArea)"]

    subgraph "Display Area Hierarchy"
        TA["Tokens DisplayArea<br/>(Above tasks, Z=high)"]
        TDA["TaskDisplayArea<br/>(Activities live here)"]
        TB["Tokens DisplayArea<br/>(Below tasks, Z=low)"]

        DC --> TA
        DC --> TDA
        DC --> TB
    end

    subgraph "Above Tasks"
        IME["IME Layer"]
        Status["Status Bar"]
        Nav["Navigation Bar"]
        TA --> IME
        TA --> Status
        TA --> Nav
    end

    subgraph "Task Display Area"
        T1["Root Task 1"]
        T2["Root Task 2"]
        TDA --> T1
        TDA --> T2
    end

    subgraph "Below Tasks"
        WP["Wallpaper"]
        TB --> WP
    end
```

The `TaskDisplayArea` (line 74) is particularly important:

```java
// frameworks/base/services/core/java/com/android/server/wm/TaskDisplayArea.java, line 74
final class TaskDisplayArea extends DisplayArea<WindowContainer> {
```

It manages the set of root tasks on a display. It provides methods like
`getFocusedRootTask()` and `getRootTaskAbove()`. These methods are critical to
find out which activity is currently focused.

### 22.3.8 RootWindowContainer

The `RootWindowContainer` (line 170) is the apex of the entire hierarchy:

```java
// frameworks/base/services/core/java/com/android/server/wm/RootWindowContainer.java, line 170
class RootWindowContainer extends WindowContainer<DisplayContent>
        implements DisplayManager.DisplayListener {
```

It contains all `DisplayContent` objects and provides system-wide operations:

- `resumeFocusedTasksTopActivities()` -- Resumes the top activity across all
  displays
- `ensureActivitiesVisible()` -- Recalculates visibility for all activities
- `findActivity()` -- Searches all tasks on all displays for an activity
- `getDefaultTaskDisplayArea()` -- Returns the default display's task area
- `getTopDisplayFocusedRootTask()` -- Returns the focused task stack

---

## 22.4 Window Addition Flow

### 22.4.1 Client-Side: From View to Session

When an app calls `WindowManager.addView()`, the request starts on the client
side in `WindowManagerGlobal`:

```mermaid
sequenceDiagram
    participant App as Application Code
    participant WM as WindowManager (WindowManagerImpl)
    participant WMG as WindowManagerGlobal
    participant VRI as ViewRootImpl
    participant Session as IWindowSession (Binder proxy)
    participant WMS as WindowManagerService

    App->>WM: addView(view, params)
    WM->>WMG: addView(view, params, display, parentWindow, userId)
    Note over WMG: Create ViewRootImpl<br/>Store in mViews, mRoots, mParams
    WMG->>VRI: new ViewRootImpl(context, display)
    WMG->>VRI: setView(view, params, panelParentView)
    Note over VRI: Measure and layout view tree
    VRI->>Session: addToDisplayAsUser("window, attrs,<br/>viewVisibility, displayId, userId, ...")
    Note over Session: This is a Binder IPC call<br/>to system_server
    Session->>WMS: addWindow(session, client, attrs, ...)
    Note over WMS: Validate, create WindowState,<br/>assign to token, set up surface
    WMS-->>Session: result code
    Session-->>VRI: result code
    Note over VRI: If success, begin drawing loop:<br/>performTraversals() -> draw()
```

### 22.4.2 Server-Side: WMS.addWindow()

The `addWindow()` method in WMS (line 1717) is one of the most important
methods in the entire window management system. It performs extensive
validation and setup:

```java
// frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java, line 1717
public AddWindowResult addWindow(Session session, IWindow client, LayoutParams attrs,
        int viewVisibility, int displayId, int requestUserId,
        @InsetsType int requestedVisibleTypes) {
```

### 22.4.3 Step-by-Step addWindow() Flow

```mermaid
flowchart TD
    Entry["addWindow() called"] --> PermCheck["mPolicy.checkAddPermission()<br/>Check window type permission"]
    PermCheck --> AcquireLock["synchronized(mGlobalLock)"]
    AcquireLock --> DisplayReady{"Display ready?"}
    DisplayReady -->|No| ErrDisplay["Throw IllegalStateException"]
    DisplayReady -->|Yes| ClientAlive{"Client alive?"}
    ClientAlive -->|No| ErrDead["Return ADD_APP_EXITING"]
    ClientAlive -->|Yes| SubWindow{"Sub-window?<br/>(type FIRST_SUB..LAST_SUB)"}

    SubWindow -->|Yes| FindParent["Find parent window"]
    SubWindow -->|No| Continue1["Continue"]
    FindParent --> ParentExists{"Parent found?"}
    ParentExists -->|No| ErrBadToken["Return ADD_BAD_SUBWINDOW_TOKEN"]
    ParentExists -->|Yes| Continue1

    Continue1 --> GetDisplay["Get DisplayContent"]
    GetDisplay --> DupCheck{"Window already<br/>in mWindowMap?"}
    DupCheck -->|Yes| ErrDup["Return ADD_DUPLICATE_ADD"]
    DupCheck -->|No| GetToken["Get/Create WindowToken"]

    GetToken --> ValidateToken{"Valid token for<br/>window type?"}
    ValidateToken -->|No| ErrBadApp["Return ADD_BAD_APP_TOKEN<br/>or ADD_NOT_APP_TOKEN"]
    ValidateToken -->|Yes| CreateWS["Create WindowState"]

    CreateWS --> AdjustParams["displayPolicy.adjustWindowParamsLw()"]
    AdjustParams --> Validate["displayPolicy.validateAddingWindowLw()"]
    Validate --> InputChannel["Open InputChannel<br/>if needed"]
    InputChannel --> RegisterWin["Register in mWindowMap"]
    RegisterWin --> AddToToken["token.addWindow(win)"]
    AddToToken --> PolicyAdd["displayPolicy.addWindowLw()"]
    PolicyAdd --> UpdateInput["Update input windows"]
    UpdateInput --> FocusUpdate["Update focus if needed"]
    FocusUpdate --> RequestLayout["Request layout traversal"]
    RequestLayout --> Return["Return ADD_OKAY + flags"]
```

### 22.4.4 Token Validation Logic

The token validation in `addWindow()` is a critical security gate. The system
verifies that the window type matches the token:

```java
// around line 1865 (simplified)
if (rootType >= FIRST_APPLICATION_WINDOW && rootType <= LAST_APPLICATION_WINDOW) {
    activity = token.asActivityRecord();
    if (activity == null) {
        // Not an app token - reject
        return WindowManagerGlobal.ADD_NOT_APP_TOKEN;
    } else if (activity.getParent() == null) {
        // Activity is exiting - reject
        return WindowManagerGlobal.ADD_APP_EXITING;
    }
} else if (rootType == TYPE_INPUT_METHOD) {
    if (token.windowType != TYPE_INPUT_METHOD) {
        return WindowManagerGlobal.ADD_BAD_APP_TOKEN;
    }
} else if (rootType == TYPE_WALLPAPER) {
    if (token.windowType != TYPE_WALLPAPER) {
        return WindowManagerGlobal.ADD_BAD_APP_TOKEN;
    }
}
// ... similar checks for VOICE_INTERACTION, ACCESSIBILITY_OVERLAY, TOAST, etc.
```

This ensures that:

- Application windows can only be created with a valid `ActivityRecord` token
- System windows must have the correct token type
- No process can create a window type it is not authorized for

### 22.4.5 WindowState Creation

When validation passes, a new `WindowState` is created:

```java
// around line 1941
final WindowState win = new WindowState(this, session, client, token, parentWindow,
        appOp[0], attrs, viewVisibility, userId,
        session.mCanAddInternalSystemWindow);
```

After creation, the window goes through:

1. **Parameter adjustment** -- `displayPolicy.adjustWindowParamsLw()` may modify
   flags and attributes.

2. **Input channel setup** -- If the window accepts input, an `InputChannel`
   pair is created. One end stays in WMS (for the input dispatcher), the other
   is sent back to the client.

3. **Registration** -- The window is added to `mWindowMap` (keyed by Binder
   token) and to its `WindowToken`.

4. **Display policy** -- `displayPolicy.addWindowLw()` handles special window
   types (status bar, navigation bar).

5. **Layout request** -- A layout traversal is scheduled so the window can
   be positioned and sized.

### 22.4.6 The addWindowInner() Method

After the main validation, `addWindowInner()` (line 2106) handles type-specific
setup:

```java
// frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java, line 2106
private AddWindowResult addWindowInner(@NonNull WindowState win,
        @NonNull DisplayPolicy displayPolicy, @NonNull ActivityRecord activity,
        @NonNull DisplayContent displayContent, @NonNull IWindow client,
        @NonNull LayoutParams attrs, int uid) {
    // ...
    win.mToken.addWindow(win);                          // add to token
    displayPolicy.addWindowLw(win, attrs);
    displayPolicy.setDropInputModePolicy(win, win.mAttrs);

    if (type == TYPE_APPLICATION_STARTING && activity != null) {
        activity.attachStartingWindow(win);             // Starting/splash window
    } else if (type == TYPE_INPUT_METHOD
            && (win.mAttrs.flags & FLAG_NOT_TOUCHABLE) == 0) {
        // In Android 17 the IME window is attached via the ImeWindowToken,
        // which is the source of truth across user-profile switches.
        final ImeWindowToken imeToken = win.mToken.asImeToken();
        if (/* token agrees with the display's current IME token */) {
            displayContent.setImeWindow(win);
        }
    } else if (type == TYPE_WALLPAPER) {
        displayContent.mWallpaperController.clearLastWallpaperTimeoutTime();
    }
    // ...
}
```

The IME-attachment path changed in Android 17. Earlier releases stored the
input-method window directly on the `DisplayContent`. The current code resolves
an `ImeWindowToken`. It attaches the window only when that token matches the
display's `ImeContainer` token. This guards against a race. In the race, a
work-profile switch moves the IME away while a stale `InputMethodService` is
still adding its window.

### 22.4.7 The Session Binder Object

Each app process that creates windows establishes a `Session` with WMS:

```java
// frameworks/base/services/core/java/com/android/server/wm/Session.java, line 110
class Session extends IWindowSession.Stub implements IBinder.DeathRecipient {
    final WindowManagerService mService;
    final IWindowSessionCallback mCallback;
    final int mUid;
    final int mPid;
```

The Session acts as a per-process proxy. The two window-add entry points (both
forwarding into `WMS.addWindow()`) are:

```java
// line 274
public AddWindowResult addToDisplay(IWindow window, WindowManager.LayoutParams attrs,
        int viewVisibility, int displayId, @InsetsType int requestedVisibleTypes) {
    return mService.addWindow(this, window, attrs, viewVisibility, displayId,
            UserHandle.getUserId(mUid), requestedVisibleTypes);
}

// line 281
public AddWindowResult addToDisplayAsUser(IWindow window, WindowManager.LayoutParams attrs,
        int viewVisibility, int displayId, int userId,
        @InsetsType int requestedVisibleTypes) {
    return mService.addWindow(this, window, attrs, viewVisibility, displayId, userId,
            requestedVisibleTypes);
}
```

The `Session` also implements `IBinder.DeathRecipient`, so when a client
process dies, all its windows are automatically cleaned up.

---

## 22.5 WindowManagerService Architecture

### 22.5.1 Class Overview

```java
// frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java, line 416
public class WindowManagerService extends IWindowManager.Stub
        implements Watchdog.Monitor, WindowManagerPolicy.WindowManagerFuncs {
```

WMS implements three interfaces:

- `IWindowManager.Stub` -- Binder service for remote clients
- `Watchdog.Monitor` -- System health monitoring
- `WindowManagerPolicy.WindowManagerFuncs` -- Policy callbacks

### 22.5.2 Core Data Structures

```java
// Active sessions (one per client process)
final ArraySet<Session> mSessions = new ArraySet<>();      // line 641

// Master window map: IWindow Binder -> WindowState
final HashMap<IBinder, WindowState> mWindowMap = new HashMap<>(); // line 644

// Input token -> WindowState mapping
final HashMap<IBinder, WindowState> mInputToWindowMap = new HashMap<>(); // line 647

// The global lock (shared with ATMS)
final WindowManagerGlobalLock mGlobalLock;                 // line 651

// Windows currently being resized
final ArrayList<WindowState> mResizingWindows = new ArrayList<>(); // line 658

// Windows with changing frames
final ArrayList<WindowState> mFrameChangingWindows = new ArrayList<>(); // line 664
```

### 22.5.3 Key Component References

```java
// Policy and layout
WindowManagerPolicy mPolicy;                          // line 618
final WindowSurfacePlacer mWindowPlacerLocked;        // line 553
final StartingSurfaceController mStartingSurfaceController; // line 530

// External services
final IActivityManager mActivityManager;              // line 620
final ActivityManagerInternal mAmInternal;            // line 621
ActivityTaskManagerService mAtmService;               // (set during init)

// Display settings
final DisplayWindowSettings mDisplayWindowSettings;   // line 633
final DisplayAreaPolicy.Provider mDisplayAreaPolicyProvider;

// Tracing and debugging
final WindowTracing mWindowTracing;                   // line 487
final TransitionTracer mTransitionTracer;
```

### 22.5.4 Constants and Configuration

```java
// Focus update modes (line 442 onward)
static final int UPDATE_FOCUS_NORMAL = 0;
static final int UPDATE_FOCUS_WILL_ASSIGN_LAYERS = 1;
static final int UPDATE_FOCUS_PLACING_SURFACES = 2;
static final int UPDATE_FOCUS_WILL_PLACE_SURFACES = 3;
static final int UPDATE_FOCUS_REMOVING_FOCUS = 4;

// Timing constants
static final int WINDOW_FREEZE_TIMEOUT_DURATION = 2000;       // line 420
static final int LAST_ANR_LIFETIME_DURATION_MSECS = 2 * 60 * 60 * 1000;

// Animation scales (line 474 onward)
static final int WINDOW_ANIMATION_SCALE = 0;
static final int TRANSITION_ANIMATION_SCALE = 1;
private static final int ANIMATION_DURATION_SCALE = 2;
```

### 22.5.5 WMS Threading Model

WMS operations run on the `android.display` thread (also called the WM
thread). This is separate from the main thread to avoid blocking UI operations
with window management work.

```mermaid
graph LR
    subgraph "system_server threads"
        Main["main thread<br/>(Looper.getMainLooper)"]
        Display["android.display thread<br/>(WMS Handler H)"]
        Anim["android.anim thread<br/>(animation)"]
        AnimThread2["android.anim.lf thread<br/>(SurfaceAnimationThread, does not hold the WM lock)"]
        UI["android.ui thread"]
    end

    subgraph "Binder threads"
        B1["Binder thread 1"]
        B2["Binder thread 2"]
        BN["Binder thread N"]
    end

    B1 -->|"acquire mGlobalLock"| Display
    B2 -->|"acquire mGlobalLock"| Display

    Display -->|"post to"| Anim
    Display -->|"post to"| UI

    style Display fill:#e8f5e9
```

The key thread model rules:

1. **All WMS state modifications** happen while holding `mGlobalLock`
2. **Binder calls** arrive on binder threads but acquire `mGlobalLock`
3. **Handler H** processes deferred operations on the display thread
4. **Animation work** is dispatched to the animation thread
5. **SurfaceFlinger transactions** can be submitted from any thread (they are
   lock-free)

### 22.5.6 The Window Surface Placer

The `WindowSurfacePlacer` is responsible for triggering layout passes:

#### Window Layout Traversal Flow

```mermaid
flowchart TD
    Trigger["State change triggers<br/>requestTraversal()"] --> Schedule["Schedule traversal<br/>via Handler"]
    Schedule --> Perform["performSurfacePlacement()"]
    Perform --> Layout["Layout all windows<br/>(compute frames)"]
    Layout --> Place["Place surfaces<br/>(set position, size, Z-order)"]
    Place --> Animate["Start animations<br/>if needed"]
    Animate --> Apply["Apply SurfaceFlinger<br/>transaction"]
    Apply --> Notify["Notify clients of<br/>new frames/configuration"]
```

### 22.5.7 Focus Management

WMS maintains the concept of the "focused window" -- the window that receives
keyboard input. Focus updates happen through `updateFocusedWindowLocked()`:

#### Focus Update Decision Flow

```mermaid
flowchart TD
    Change["Window added/removed/<br/>visibility changed"] --> UpdateFocus["updateFocusedWindowLocked()"]
    UpdateFocus --> Compute["findFocusedWindow()<br/>(DisplayContent)<br/>Walk hierarchy top-down"]
    Compute --> Changed{"Focus changed?"}
    Changed -->|No| Done["No-op"]
    Changed -->|Yes| NotifyOld["Notify old focus:<br/>window losing focus"]
    NotifyOld --> SetNew["Set new mCurrentFocus"]
    SetNew --> NotifyNew["Notify new focus:<br/>window gaining focus"]
    NotifyNew --> UpdateInput["Update InputDispatcher<br/>focus window"]
    UpdateInput --> UpdateAMS["Notify AMS of<br/>app focus change"]
    UpdateAMS --> Done2["Done"]
```

The focus computation walks the window hierarchy from top to bottom, looking
for the first window that:

1. Can receive focus (`FLAG_NOT_FOCUSABLE` is not set)
2. Is visible
3. Belongs to the current user (or is a system window)

### 22.5.8 The PriorityDumper

WMS provides diagnostic dumps at three priority levels:

```java
// line 551
private final PriorityDump.PriorityDumper mPriorityDumper = new PriorityDump.PriorityDumper() {
    @Override
    public void dumpCritical(...) {
        doDump(fd, pw, new String[] {"-a"}, asProto);
    }

    @Override
    public void dumpHigh(...) {
        // Dump visible activities and window clients
        mAtmService.dumpActivity(fd, pw, "all", ...);
        dumpVisibleWindowClients(fd, pw, timeoutMs);
    }

    @Override
    public void dump(...) {
        doDump(fd, pw, args, asProto);
    }
};
```

This three-tier approach ensures that critical diagnostic data can be
collected quickly (for ANR dumps), while full dumps are available for
deeper debugging.

---

## 22.6 Intent Resolution and Activity Startup

### 22.6.1 Explicit vs. Implicit Intents

When `startActivity()` is called, the system must determine which activity
should handle the intent. This is done through the `ResolveInfo` lookup.

**Explicit intents** specify the exact component:
```java
// Component is set -- resolution is direct
Intent intent = new Intent(context, DetailActivity.class);
```

**Implicit intents** describe an action and let the system find matches:
```java
// No component -- PackageManager resolves
Intent intent = new Intent(Intent.ACTION_VIEW, uri);
```

### 22.6.2 The Resolution Pipeline

```mermaid
sequenceDiagram
    participant AS as ActivityStarter
    participant Req as Request
    participant ATS as ActivityTaskSupervisor
    participant PMS as PackageManagerService
    participant Resolver as IntentResolver

    AS->>Req: resolveActivity(mSupervisor)
    Req->>ATS: resolveIntent(intent, resolvedType, userId, flags)
    ATS->>PMS: PackageManagerInternal.resolveIntent()
    PMS->>Resolver: queryIntentActivities()

    alt Explicit Intent
        Resolver->>PMS: Look up component directly
        PMS-->>ATS: ResolveInfo (single match)
    else Implicit Intent
        Resolver->>Resolver: Match action, categories, data
        Resolver->>PMS: Return matching list
        alt Single match
            PMS-->>ATS: ResolveInfo (best match)
        else Multiple matches
            PMS-->>ATS: ResolverActivity (chooser)
        else No matches
            PMS-->>ATS: null (ActivityNotFoundException)
        end
    end

    ATS-->>Req: ResolveInfo
    Req->>AS: Set mRequest.activityInfo, mRequest.resolveInfo
```

### 22.6.3 ActivityStarter Pipeline Stages

The `ActivityStarter` (line 175) processes each start request through a
well-defined pipeline:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityStarter.java, line 175
class ActivityStarter {
    private final ActivityTaskManagerService mService;          // line 194
    private final RootWindowContainer mRootWindowContainer;     // line 195
    private final ActivityTaskSupervisor mSupervisor;           // line 196
    private final ActivityStartInterceptor mInterceptor;        // line 197
    private final ActivityStartController mController;           // line 198
```

The ActivityStarter uses a **pool** pattern to avoid allocation:

```java
// line 332
static class DefaultFactory implements Factory {
    private final int MAX_STARTER_COUNT = 3;
    private SynchronizedPool<ActivityStarter> mStarterPool =
            new SynchronizedPool<>(MAX_STARTER_COUNT);

    @Override
    public ActivityStarter obtain() {
        ActivityStarter starter = mStarterPool.acquire();
        if (starter == null) {
            if (mService.mRootWindowContainer == null) {
                throw new IllegalStateException("Too early to start activity.");
            }
            UserHelper userHelper = android.multiuser.Flags.hsuAllowlistActivities()
                    ? new UserHelper(mService.getUserManagerInternal())
                    : null;
            starter = new ActivityStarter(mController, mService, mSupervisor, mInterceptor,
                    userHelper);
        }
        return starter;
    }
}
```

The pool holds at most 3 instances because at most 3 can be active
simultaneously. These are the last completed starter (for logging), the
current starter, and a re-entrant starter from the current one.

### 22.6.4 computeLaunchingTaskFlags()

This method (line 3026) determines which task the activity will land in by
adjusting the intent flags:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityStarter.java, line 3026
private void computeLaunchingTaskFlags() {
```

Key rules implemented:

1. **No source + no explicit task** -- Forces `FLAG_ACTIVITY_NEW_TASK`:
   ```java
   if (mSourceRecord == null) {
       if ((mLaunchFlags & FLAG_ACTIVITY_NEW_TASK) == 0 && mInTask == null) {
           Slog.w(TAG, "startActivity called from non-Activity context; forcing "
                   + "Intent.FLAG_ACTIVITY_NEW_TASK for: " + mIntent);
           mLaunchFlags |= FLAG_ACTIVITY_NEW_TASK;
       }
   }
   ```

2. **Source is singleInstance** -- New activity must go in its own task:
   ```java
   } else if (mSourceRecord.launchMode == LAUNCH_SINGLE_INSTANCE) {
       mLaunchFlags |= FLAG_ACTIVITY_NEW_TASK;
   }
   ```

3. **Target is singleInstance/singleTask** -- Always gets its own task:
   ```java
   } else if (isLaunchModeOneOf(LAUNCH_SINGLE_INSTANCE, LAUNCH_SINGLE_TASK)) {
       mLaunchFlags |= FLAG_ACTIVITY_NEW_TASK;
   }
   ```

4. **LAUNCH_ADJACENT** -- Requires both `NEW_TASK` and a source record. In
   Android 17 this branch also honors a per-task opt-out. Even with the flags
   set, the request is downgraded if the source task (or any ancestor) has
   `isLaunchAdjacentDisabled()`:
   ```java
   if ((mLaunchFlags & FLAG_ACTIVITY_LAUNCH_ADJACENT) != 0) {
       final boolean hasNewTaskFlag = (mLaunchFlags & FLAG_ACTIVITY_NEW_TASK) != 0;
       if (!hasNewTaskFlag || mSourceRecord == null) {
           mLaunchFlags &= ~FLAG_ACTIVITY_LAUNCH_ADJACENT;
       }
       if (mSourceRecord != null && mSourceRecord.getTask() != null
               && mSourceRecord.getTask().isLaunchAdjacentDisabled()) {
           mLaunchFlags &= ~FLAG_ACTIVITY_LAUNCH_ADJACENT;
       }
   }
   ```

### 22.6.5 computeTargetTask()

This method (line 2306) determines the existing task to reuse (or null for a
new task):

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityStarter.java, line 2306
private Task computeTargetTask() {
    if (mStartActivity.resultTo == null && mInTask == null && !mAddingToTask
            && (mLaunchFlags & FLAG_ACTIVITY_NEW_TASK) != 0) {
        // A new task should be created instead of using existing one.
        return null;
    } else if (mSourceRecord != null) {
        return mSourceRecord.getTask();        // Same task as caller
    } else if (mInTask != null) {
        // Explicit task specified (from AppTaskImpl)
        if (!mInTask.isAttached()) {
            getOrCreateRootTask(mStartActivity, mLaunchFlags, mInTask, mOptions);
        }
        return mInTask;
    } else {
        // Fallback: use the top task of a new/existing root task
        final Task rootTask = getOrCreateRootTask(mStartActivity, mLaunchFlags,
                null, mOptions);
        final ActivityRecord top = rootTask.getTopNonFinishingActivity();
        if (top != null) {
            return top.getTask();
        } else {
            rootTask.removeIfPossible("computeTargetTask");
        }
    }
    return null;
}
```

Decision tree:

#### `computeTargetTask()` Decision Tree

```mermaid
flowchart TD
    Start["computeTargetTask()"] --> CheckNewTask{"FLAG_ACTIVITY_NEW_TASK<br/>and no resultTo,<br/>no inTask?"}
    CheckNewTask -->|Yes| ReturnNull["return null<br/>(create new task)"]
    CheckNewTask -->|No| CheckSource{"mSourceRecord<br/>!= null?"}
    CheckSource -->|Yes| ReturnSourceTask["return sourceRecord.getTask()<br/>(same task as caller)"]
    CheckSource -->|No| CheckInTask{"mInTask != null?"}
    CheckInTask -->|Yes| ReturnInTask["return mInTask<br/>(explicitly specified task)"]
    CheckInTask -->|No| Fallback["Get or create root task,<br/>use its top activity's task"]
    Fallback --> HasTop{"Top activity<br/>exists?"}
    HasTop -->|Yes| ReturnTop["return top.getTask()"]
    HasTop -->|No| RemoveEmpty["Remove empty root task<br/>return null"]
```

### 22.6.6 Launch Modes Explained

The launch mode (from `AndroidManifest.xml`) fundamentally affects how
activities are placed in tasks:

| Launch Mode | Flag | Behavior |
|-------------|------|----------|
| `standard` | Default | New instance in caller's task |
| `singleTop` | `LAUNCH_SINGLE_TOP` | Reuse if already at top of task (calls `onNewIntent()`) |
| `singleTask` | `LAUNCH_SINGLE_TASK` | One instance per task; brings task to front |
| `singleInstance` | `LAUNCH_SINGLE_INSTANCE` | One instance in its own exclusive task |
| `singleInstancePerTask` | `LAUNCH_SINGLE_INSTANCE_PER_TASK` | One instance per task, but multiple tasks allowed |

```mermaid
graph TB
    subgraph "standard"
        S_T1["Task"]
        S_A["Activity A"]
        S_B["Activity B"]
        S_A2["Activity A (new)"]
        S_T1 --> S_A
        S_A --> S_B
        S_B --> S_A2
    end

    subgraph "singleTop"
        ST_T1["Task"]
        ST_A["Activity A"]
        ST_B["Activity B &#9888;"]
        ST_T1 --> ST_A
        ST_A --> ST_B
        ST_B -.->|"if B at top:<br/>onNewIntent()"| ST_B
    end

    subgraph "singleTask"
        STK_T1["Task"]
        STK_A["Activity A &#9888;"]
        STK_B["Activity B"]
        STK_T1 --> STK_A
        STK_A --> STK_B
        STK_A -.->|"clear above,<br/>onNewIntent()"| STK_A
    end

    subgraph "singleInstance"
        SI_T1["Task 1"]
        SI_A["Activity A"]
        SI_T2["Task 2 (exclusive)"]
        SI_B["Activity B"]
        SI_T1 --> SI_A
        SI_T2 --> SI_B
    end
```

### 22.6.7 Background Activity Launch (BAL) Restrictions

Starting with Android 10, apps cannot start activities from the background
unless they meet specific criteria. The `BackgroundActivityStartController`
evaluates a `BalVerdict`:

```java
// ActivityStarter.java, line 213
@VisibleForTesting(visibility = VisibleForTesting.Visibility.PRIVATE)
BalVerdict mBalVerdict;
```

The BAL check happens in `isAllowedToStart()` (line 2359):

```java
boolean blockBalInTask = (newTask
        || !targetTask.isUidPresent(mCallingUid)
        || (LAUNCH_SINGLE_INSTANCE == mLaunchMode
            && targetTask.inPinnedWindowingMode()));

if (mBalVerdict.blocks() && blockBalInTask
        && handleBackgroundActivityAbort(r)) {
    Slog.e(TAG, "Abort background activity starts from " + mCallingUid);
    return START_ABORTED;
}
```

BAL is allowed when:

- The calling app has a visible window
- The calling app has a pending activity result
- The calling app recently had a visible activity
- The calling app is bound by a system service with `BIND_ALLOW_BACKGROUND_ACTIVITY_STARTS`
- The caller is a device owner or profile owner
- The caller has the `START_ACTIVITIES_FROM_BACKGROUND` permission

Android 17 QPR2 also reports aborted launches to apps and `StrictMode`. `ActivityStarter.getExternalResult()` (`ActivityStarter.java:1715-1721`) returns `START_ABORTED` instead of `START_SUCCESS` when `bal_report_aborted_activity_starts` is enabled. Meanwhile, `ActivityLaunchStrictModeController` dispatches violation callbacks to registered apps (section 22.33.8).

### 22.6.8 The Activity Interceptor Chain

Before an activity is actually started, a chain of interceptors can modify
or block the launch:

```java
// ATMS fields (line 528)
private SparseArray<ActivityInterceptorCallback> mActivityInterceptorCallbacks =
        new SparseArray<>();
```

Interceptor ordering is defined by ranges:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityInterceptorCallback.java
// SYSTEM_FIRST_ORDERED_ID (0) through SYSTEM_LAST_ORDERED_ID for system
// MAINLINE_FIRST_ORDERED_ID (1000) through MAINLINE_LAST_ORDERED_ID for mainline
```

Common interceptors include:

1. **Permissions Review** -- Shows runtime permission dialog if needed
2. **Suspended App** -- Blocks launches of suspended apps
3. **Confirm Credentials** -- Handles work profile unlock
4. **Dream** -- Handles launching during dream/screensaver
5. **Harmful App Warning** -- Shows warning for sideloaded apps

### 22.6.9 The Task Weight Limit

An important safety mechanism prevents apps from creating too many activities
in a single task:

```java
// ActivityStarter.java, line 188
private static final long MAX_TASK_WEIGHT_FOR_ADDING_ACTIVITY = 300;

// in startActivityInner() (around line 2059)
if (targetTask != null) {
    if (targetTask.getTreeWeight() > MAX_TASK_WEIGHT_FOR_ADDING_ACTIVITY) {
        Slog.e(TAG, "Remove " + targetTask + " because it has contained too many"
                + " activities or windows (abort starting " + r
                + " from uid=" + mCallingUid);
        targetTask.removeImmediately("bulky-task");
        return START_ABORTED;
    }
}
```

The "tree weight" counts all activities and windows in the task hierarchy. If
it exceeds 300, the entire task is forcibly removed. This prevents malicious
or buggy apps from exhausting system resources (particularly SurfaceFlinger
surfaces).

---

## 22.7 Process Management

### 22.7.1 The Process State Controller (Android 17)

Android 17 carved the OOM-adjustment machinery out of the `am` package into a
new `com.android.server.am.psc` (Process State Controller) sub-package. This is
the single largest structural change to process management since the AMS/ATMS
split. The README in that package states its goals plainly. The goals are to isolate the OOM
adjuster logic, to expose a clear `ProcessStateController` interface, and to
centralize all process state that affects OOM adjustment.

```
frameworks/base/services/core/java/com/android/server/am/psc/
    ProcessStateController.java   -- public entry point (builder + sessions)
    OomAdjuster.java              -- abstract OOM adjuster (line 190)
    OomAdjusterImpl.java          -- graph-based implementation (line 125)
    Constants.java                -- OOM adj + scheduling-group constants
    ProcessNode.java              -- a process in the importance graph
    GraphEdge.java                -- abstract directional edge base class
    ProcessEdge.java              -- intrinsic per-process edge (system -> process)
    ServiceBindingEdge.java       -- service binding edge (client -> service host)
    ProviderBindingEdge.java      -- provider binding edge (client -> provider host)
    CapabilityController.java     -- propagates capabilities across edges
    ProcessRecordInternal.java    -- per-process state owned by psc
    ...
```

AMS no longer constructs an `OomAdjuster` directly. Instead it builds a
`ProcessStateController` and obtains the adjuster from it:

```java
// ActivityManagerService.java, lines 2796-2805
mProcessStateController = new ProcessStateController
        .Builder(mProcessList, activeUids, oomConstants, new OomAdjusterCallback())
        .setLockObject(this)
        .setProcLockObject(this.mProcLock)
        .setProcStatsUpdater(mProcStatsUpdater)
        .setTopProcessChangeCallback(this::updateTopAppListeners)
        .setProcessLruUpdater(mProcessList)
        .setHostingTypeProvider(this)
        .build();
mOomAdjuster = mProcessStateController.getOomAdjuster();
```

`ProcessStateController` exposes a *session* API for batching updates
(`startBatchSession()`, `startServiceBatchSession()`) and update entry points
(`runUpdate()`, `runPendingUpdate()`, `runFullUpdate()`, `runFollowUpUpdate()`).
Callers that previously poked the `OomAdjuster` now go through the controller,
which keeps process-state bookkeeping consistent. The package is still being
landed incrementally (tracked internally by the AOSP team). For that reason, some logic still
lives in the legacy `am` classes. However, the constants, the adjuster, and the new
graph model are firmly in `psc`.

### 22.7.2 OOM Adjustment Values

The OOM adjustment (oom_adj) value determines how aggressively the Low Memory
Killer Daemon (LMKD) will terminate a process. Lower values mean higher
priority. In Android 17 these constants moved from `ProcessList` to
`com.android.server.am.psc.Constants`:

```java
// frameworks/base/services/core/java/com/android/server/am/psc/Constants.java
public static final int SYSTEM_ADJ = -900;                       // line 178 - System process
public static final int PERSISTENT_PROC_ADJ = -800;              // line 174 - Persistent services
public static final int PERSISTENT_SERVICE_ADJ = -700;           // line 170 - Persistent bindings
public static final int FOREGROUND_APP_ADJ = 0;                  // line 166 - Current foreground app
public static final int PERCEPTIBLE_RECENT_FOREGROUND_APP_ADJ = 50;  // line 162 - Recently top, now FGS
public static final int VISIBLE_APP_ADJ = 100;                   // line 151 - Visible but not foreground
public static final int PERCEPTIBLE_APP_ADJ = 200;               // line 143 - Perceptible (e.g. BG music)
public static final int PERCEPTIBLE_MEDIUM_APP_ADJ = 225;        // line 138 - Perceptible medium
public static final int PERCEPTIBLE_LOW_APP_ADJ = 250;           // line 133 - Perceptible low
public static final int BACKUP_APP_ADJ = 300;                    // line 129 - Backup in progress
public static final int HEAVY_WEIGHT_APP_ADJ = 400;              // line 125 - Heavy-weight app
public static final int SERVICE_ADJ = 500;                       // line 120 - Background service
public static final int HOME_APP_ADJ = 600;                      // line 116 - Home app
public static final int PREVIOUS_APP_ADJ = 700;                  // line 106 - Previous app (quick switch)
public static final int SERVICE_B_ADJ = 800;                     // line 94  - Old service (B list)
public static final int CACHED_APP_MIN_ADJ = 900;                // line 81  - Cached app (invisible)
public static final int CACHED_APP_MAX_ADJ = 999;                // line 80
```

`ProcessList` still imports these (e.g.
`import static com.android.server.am.psc.Constants.CACHED_APP_MAX_ADJ;`) and
prints them in `dumpsys activity oom`, but the source of truth is now the `psc`
package.

This forms a priority ladder:

```mermaid
graph LR
    subgraph "Process Priority (OOM adj)"
        direction TB
        SYS["-900: SYSTEM<br/>Never killed"]
        PERS["-800: PERSISTENT<br/>Telephony, etc."]
        PERSVC["-700: PERSISTENT_SERVICE"]
        FG["0: FOREGROUND<br/>Current top app"]
        PERC_R["50: RECENT FG"]
        VIS["100: VISIBLE<br/>Behind dialog"]
        PERC["200: PERCEPTIBLE<br/>BG music"]
        PERC_M["225: PERCEPTIBLE_MED"]
        PERC_L["250: PERCEPTIBLE_LOW"]
        BACKUP["300: BACKUP"]
        HEAVY["400: HEAVY_WEIGHT"]
        SVC["500: SERVICE"]
        HOME["600: HOME"]
        PREV["700: PREVIOUS"]
        SVC_B["800: SERVICE_B"]
        CACHED["900-999: CACHED<br/>First to be killed"]

        SYS ~~~ PERS
        PERS ~~~ PERSVC
        PERSVC ~~~ FG
        FG ~~~ PERC_R
        PERC_R ~~~ VIS
        VIS ~~~ PERC
        PERC ~~~ PERC_M
        PERC_M ~~~ PERC_L
        PERC_L ~~~ BACKUP
        BACKUP ~~~ HEAVY
        HEAVY ~~~ SVC
        SVC ~~~ HOME
        HOME ~~~ PREV
        PREV ~~~ SVC_B
        SVC_B ~~~ CACHED
    end

    style SYS fill:#c8e6c9
    style PERS fill:#c8e6c9
    style FG fill:#e8f5e9
    style VIS fill:#fff9c4
    style CACHED fill:#ffcdd2
```

### 22.7.3 Scheduling Groups

In addition to OOM adj, processes are assigned scheduling groups that affect
CPU allocation. These constants moved to `psc/Constants.java` alongside the OOM
adj values:

```java
// frameworks/base/services/core/java/com/android/server/am/psc/Constants.java, lines 204-218
public static final int SCHED_GROUP_UNDEFINED = Integer.MIN_VALUE;
public static final int SCHED_GROUP_BACKGROUND = 0;
static final int SCHED_GROUP_RESTRICTED = 1;
public static final int SCHED_GROUP_DEFAULT = 2;
public static final int SCHED_GROUP_TOP_APP = 3;
public static final int SCHED_GROUP_TOP_APP_BOUND = 4;
public static final int SCHED_GROUP_FOREGROUND_WINDOW = 5;
```

The scheduling group maps directly to Linux cgroup settings:

- `SCHED_GROUP_BACKGROUND` -> `background` cgroup (limited CPU)
- `SCHED_GROUP_DEFAULT` -> `foreground` cgroup (normal CPU)
- `SCHED_GROUP_TOP_APP` -> `top-app` cgroup (priority CPU, potentially FIFO scheduling)

### 22.7.4 ProcessRecord Structure

Each running process is tracked by a `ProcessRecord`:

```java
// frameworks/base/services/core/java/com/android/server/am/ProcessRecord.java, line 89
class ProcessRecord extends ProcessRecordInternal implements WindowProcessListener,
        ... {
    final ActivityManagerService mService;       // where we came from
    volatile ApplicationInfo info;               // first app in the process
    final ProcessInfo processInfo;               // process-specific manifest info
    final boolean appZygote;                     // forked from the app zygote

    private UidRecord mUidRecord;
    private final PackageList mPkgList;
```

Note that `ProcessRecordInternal` is itself part of the Android 17 `psc`
refactor -- it lives in `com.android.server.am.psc` and is imported into
`ProcessRecord` (`import com.android.server.am.psc.ProcessRecordInternal;`). It
holds the process state that the OOM adjuster reads while traversing the
importance graph.

ProcessRecord fields track:

- **Identity**: UID, PID, process name, application info
- **State**: current process state, OOM adj, scheduling group
- **Components**: running activities, services, providers, receivers
- **Resource usage**: CPU time, memory, battery consumption
- **Lifecycle**: start time, death callbacks, crash history

### 22.7.5 Process Start via Zygote

When a new activity needs to be launched in a process that does not yet exist,
the system forks it from the Zygote. The flow goes through `ProcessList.startProcess()`:

```java
// frameworks/base/services/core/java/com/android/server/am/ProcessList.java, line 2498
private Process.ProcessStartResult startProcess(HostingRecord hostingRecord,
        String entryPoint, ProcessRecord app, int uid, int[] gids,
        int runtimeFlags, int zygotePolicyFlags, int mountExternal,
        String seInfo, String requiredAbi, String instructionSet,
        String invokeWith, long startTime) {
```

```mermaid
sequenceDiagram
    participant ATMS
    participant AMS
    participant PL as ProcessList
    participant Zygote as Zygote Process
    participant New as New App Process

    ATMS->>AMS: startProcessAsync(processName, info, ...)
    AMS->>PL: startProcessLocked(app, hostingRecord, ...)
    Note over PL: Prepare process parameters<br/>GIDs, runtime flags,<br/>SE Linux info

    PL->>PL: startProcessLocked()<br/>(second overload)
    Note over PL: Choose Zygote type:<br/>- Regular Zygote<br/>- WebView Zygote<br/>- App Zygote

    PL->>PL: startProcess()
    Note over PL: Trace.traceBegin("Start proc")

    alt Regular Zygote
        PL->>Zygote: Process.start()<br/>via ZygoteProcess.start()
        Note over Zygote: fork() + specialize
    else App Zygote
        PL->>Zygote: appZygote.startProcess()
        Note over Zygote: fork() from app zygote
    else WebView Zygote
        PL->>Zygote: Process.startWebView()
    end

    Zygote->>New: Fork child process
    New->>New: ActivityThread.main()
    New->>AMS: attachApplication(IApplicationThread)
    AMS->>AMS: bindApplication()
    AMS->>ATMS: attachApplication(app)
    ATMS->>ATMS: Schedule pending activities<br/>for this process
    ATMS->>New: scheduleTransaction(LaunchActivityItem)
```

### 22.7.6 Zygote Policy Flags

The `startProcessLocked()` method uses policy flags, defined in
`android.os.Process`, to hint to the Zygote about process priority:

```java
// frameworks/base/core/java/android/os/Process.java, lines 715-743
public static final int ZYGOTE_POLICY_FLAG_EMPTY = 0;
public static final int ZYGOTE_POLICY_FLAG_LATENCY_SENSITIVE = 1 << 0; // Top app
public static final int ZYGOTE_POLICY_FLAG_BATCH_LAUNCH = 1 << 1;      // Boot-time batch
public static final int ZYGOTE_POLICY_FLAG_SYSTEM_PROCESS = 1 << 2;    // System server
```

When launching the top app's process, `ZYGOTE_POLICY_FLAG_LATENCY_SENSITIVE`
is used to signal that this fork should be prioritized.

### 22.7.7 ProcessList and LMKD Communication

ProcessList communicates with the Low Memory Killer Daemon through a local
socket using a binary protocol:

```java
// frameworks/base/services/core/java/com/android/server/am/ProcessList.java, lines 309-320
static final byte LMK_TARGET = 0;          // Set kill thresholds
static final byte LMK_PROCPRIO = 1;        // Set process priority
static final byte LMK_PROCREMOVE = 2;      // Process removed
static final byte LMK_PROCPURGE = 3;       // Purge all entries
static final byte LMK_GETKILLCNT = 4;      // Get kill count
static final byte LMK_SUBSCRIBE = 5;       // Subscribe to events
static final byte LMK_PROCKILL = 6;        // Kill notification (unsolicited)
static final byte LMK_UPDATE_PROPS = 7;    // Update properties
static final byte LMK_KILL_OCCURRED = 8;   // Kill event to subscribers
static final byte LMK_START_MONITORING = 9; // Start delayed monitoring
static final byte LMK_BOOT_COMPLETED = 10; // Boot completion signal
static final byte LMK_PROCS_PRIO = 11;     // Batch priority update
```

When OOM adj changes, ProcessList sends `LMK_PROCPRIO` commands to LMKD, which
writes the values to `/proc/<pid>/oom_score_adj`. When memory is low, LMKD
kills processes with the highest oom_score_adj first.

### 22.7.8 The OomAdjuster and the Importance Graph

In Android 17 the `OomAdjuster` is an abstract class in the `psc` package, with
the concrete logic in `OomAdjusterImpl`:

```java
// frameworks/base/services/core/java/com/android/server/am/psc/OomAdjuster.java, line 186
public abstract class OomAdjuster {

// frameworks/base/services/core/java/com/android/server/am/psc/OomAdjusterImpl.java, line 130
public class OomAdjusterImpl extends OomAdjuster {
```

The implementation models the system as an **importance graph**. Each process
is a `ProcessNode` (embedded in its `ProcessRecordInternal`). Service or
provider bindings are `ServiceBindingEdge` / `ProviderBindingEdge` objects
(subclasses of the abstract `GraphEdge`). They connect a client node to a server
node. `ProcessEdge` is the intrinsic system-to-process edge derived from
the process's own attributes.

A `CapabilityController` walks these edges to
propagate capabilities and importance from clients to the processes they bind.
The core per-process computation is `OomAdjusterImpl.computeOomAdjLSP()`, reached from
`performUpdateOomAdjLSP()`.

Behind `com.android.server.am.enable_capability_controller_computation`
(`frameworks/base/services/core/java/com/android/server/am/flags.aconfig:90-97`, `ENABLED` and
`READ_ONLY` in `cp3a`), `OomAdjusterImpl` instantiates `CapabilityController` at line 636. It
runs `mCapabilityController.fullUpdate()` at line 825 and `partialUpdate()` at line 994. During
`computeOomAdjLSP()`, it clears and updates intrinsic implicit CPU time capability on each
`ProcessNode` (`OomAdjusterImpl.java:1193, 1243`). `ProcessGraph.isEnabled()` (`ProcessGraph.java:73`)
activates the graph whenever capability or proc-state computation is on, and `ProcessNode.forEachIncomingEdge()`
(`ProcessGraph.java:480-515`) feeds client edges into `CapabilityController`.

The computation considers:

1. **Top activity** -- The process running the top-most visible activity gets
   `FOREGROUND_APP_ADJ`
2. **Visible activities** -- Processes with visible-but-not-top activities get
   `VISIBLE_APP_ADJ`
3. **Service bindings** -- Client importance propagates to service processes
4. **Foreground services** -- Get `PERCEPTIBLE_APP_ADJ` or similar
5. **Recent use** -- The previous app gets `PREVIOUS_APP_ADJ`
6. **Home app** -- Gets `HOME_APP_ADJ` (special protection)
7. **Cached** -- Everything else falls into the cached range (900-999)

#### `computeOomAdjLSP()` Priority Flow

```mermaid
flowchart TD
    Start["computeOomAdjLSP()"] --> IsTop{"Running top<br/>activity?"}
    IsTop -->|Yes| TopAdj["adj = FOREGROUND_APP_ADJ (0)"]
    IsTop -->|No| IsVisible{"Has visible<br/>activity?"}
    IsVisible -->|Yes| VisAdj["adj = VISIBLE_APP_ADJ (100)"]
    IsVisible -->|No| HasFGS{"Has foreground<br/>service?"}
    HasFGS -->|Yes| FGSAdj["adj = PERCEPTIBLE_APP_ADJ (200)"]
    HasFGS -->|No| IsPrev{"Is previous<br/>app?"}
    IsPrev -->|Yes| PrevAdj["adj = PREVIOUS_APP_ADJ (700)"]
    IsPrev -->|No| IsHome{"Is home<br/>app?"}
    IsHome -->|Yes| HomeAdj["adj = HOME_APP_ADJ (600)"]
    IsHome -->|No| HasService{"Has running<br/>service?"}
    HasService -->|Yes| SvcAdj["adj = SERVICE_ADJ (500)"]
    HasService -->|No| CachedAdj["adj = CACHED_APP_MIN_ADJ (900)<br/>to CACHED_APP_MAX_ADJ (999)"]

    TopAdj --> PropBindings["Propagate through<br/>service bindings"]
    VisAdj --> PropBindings
    FGSAdj --> PropBindings
    PrevAdj --> PropBindings
    HomeAdj --> PropBindings
    SvcAdj --> PropBindings
    CachedAdj --> PropBindings

    PropBindings --> SetSchedGroup["Assign scheduling group"]
    SetSchedGroup --> NotifyLMKD["Notify LMKD<br/>(if adj changed)"]
```

### 22.7.9 Process States

Beyond OOM adj, each process has a "process state" that is reported to apps
via `ActivityManager.RunningAppProcessInfo`:

```java
// From ActivityManager.java (not in our files, but referenced)
PROCESS_STATE_TOP = 2;                    // Running the foreground activity
PROCESS_STATE_BOUND_TOP = 3;              // Bound to a top app
PROCESS_STATE_FOREGROUND_SERVICE = 4;     // Running a foreground service
PROCESS_STATE_BOUND_FOREGROUND_SERVICE = 5;
PROCESS_STATE_IMPORTANT_FOREGROUND = 6;   // Important foreground work
PROCESS_STATE_IMPORTANT_BACKGROUND = 7;   // Important background work
PROCESS_STATE_TRANSIENT_BACKGROUND = 8;   // Transient background
PROCESS_STATE_BACKUP = 9;                 // Backup operation
PROCESS_STATE_SERVICE = 10;               // Running a service
PROCESS_STATE_RECEIVER = 11;              // Executing a broadcast receiver
PROCESS_STATE_TOP_SLEEPING = 12;          // Top app while screen off
PROCESS_STATE_HEAVY_WEIGHT = 13;          // Heavy-weight process
PROCESS_STATE_HOME = 14;                  // Home process
PROCESS_STATE_LAST_ACTIVITY = 15;         // Has a recently-used activity
PROCESS_STATE_CACHED_ACTIVITY = 16;       // Cached with activity
PROCESS_STATE_CACHED_ACTIVITY_CLIENT = 17;
PROCESS_STATE_CACHED_RECENT = 18;         // Cached, in recents
PROCESS_STATE_CACHED_EMPTY = 19;          // Cached, no content
```

Behind `android.app.top_sleeping_imperceptible`
(`frameworks/base/core/java/android/app/activity_manager.aconfig:105-113`, `ENABLED` and `READ_ONLY`
in `cp4a`), `ActivityManager.isProcStateJankPerceptible()` (`ActivityManager.java:1375-1385`)
excludes `PROCESS_STATE_TOP_SLEEPING`. Only `PROCESS_STATE_PERSISTENT_UI`, `PROCESS_STATE_TOP`,
and `PROCESS_STATE_IMPORTANT_FOREGROUND` count as jank-perceptible.

### 22.7.10 CachedAppOptimizer (Freezer)

Modern Android (11+) uses the CachedAppOptimizer to freeze cached processes:

```java
// ActivityManagerService.java, line 791
private CachedAppOptimizer mCachedAppOptimizer;
```

When a process becomes cached, the optimizer can:

1. **Compact** its memory (RSS compaction using `process_madvise`)
2. **Freeze** it using cgroup freezer v2, stopping all threads
3. **Unfreeze** it when needed (e.g., broadcast received, service bind)

This significantly reduces power consumption by preventing cached apps from
consuming CPU cycles.

### 22.7.11 The Process LRU List

AMS maintains a Least Recently Used (LRU) list of all processes. This list
is used when the system needs to determine which processes to kill:

The LRU list is divided into sections:

1. **Activities** -- Processes with activities (front of list = most recent)
2. **Services** -- Processes running services
3. **Other** -- Everything else (back of list = least recent)

```mermaid
graph LR
    subgraph "LRU List (most recent -> least recent)"
        direction LR
        A1["Process A<br/>(top activity)"]
        A2["Process B<br/>(visible activity)"]
        S1["Process C<br/>(running service)"]
        S2["Process D<br/>(bound service)"]
        O1["Process E<br/>(cached)"]
        O2["Process F<br/>(empty)"]

        A1 --> A2 --> S1 --> S2 --> O1 --> O2
    end

    style A1 fill:#c8e6c9
    style A2 fill:#e8f5e9
    style S1 fill:#fff9c4
    style S2 fill:#fff9c4
    style O1 fill:#ffcdd2
    style O2 fill:#ffcdd2
```

---

## 22.8 Deep Dive: The setState() Method and State Transitions

Understanding how `ActivityRecord.setState()` works is critical because
every lifecycle transition flows through it.

### 22.8.1 setState() Implementation

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityRecord.java, line 6030
void setState(State state, String reason) {
    ProtoLog.v(WM_DEBUG_STATES, "State movement: %s from:%s to:%s reason:%s",
            this, mState, state, reason);

    if (state == mState) {
        ProtoLog.v(WM_DEBUG_STATES, "State unchanged from:%s", state);
        return;
    }

    final State prevState = mState;
    mState = state;

    final TaskFragment taskFragment = getTaskFragment();
    if (taskFragment != null) {
        taskFragment.onActivityStateChanged(this, state, reason);
    }
    // ...
```

The method performs these key actions after updating the state:

1. **Notifies the TaskFragment** -- The containing task fragment needs to know
   about state changes to manage its own visibility and lifecycle.

2. **Updates service connection visibility** -- via `updateVisibleForServiceConnection()`.

3. **Triggers process state recalculation** -- via
   `mTaskSupervisor.onProcessActivityStateChanged(app, false)`.

4. **State-specific side effects** (the `switch (state)` block):

```java
switch (state) {
    case RESUMED:
        mAtmService.updateBatteryStats(this, true);
        mAtmService.updateActivityUsageStats(this, Event.ACTIVITY_RESUMED);
        // Fall through to STARTED
    case STARTED:
        // Update process info to foreground
        if (app != null) {
            app.updateProcessInfo(false, true, true, true);
        }
        mAtmService.mH.post(this::notifyActivityStartedToContentCaptureService);
        break;
    case PAUSED:
        mAtmService.updateBatteryStats(this, false);
        mAtmService.updateActivityUsageStats(this, Event.ACTIVITY_PAUSED);
        break;
    case STOPPING:
        // An activity can be STOPPED directly from RESUMED; record the PAUSED
        // usage in that case since it is conceptually cycled through PAUSED.
        if (prevState == RESUMED) {
            mAtmService.updateBatteryStats(this, false);
            mAtmService.updateActivityUsageStats(this, Event.ACTIVITY_PAUSED);
        }
        break;
    case STOPPED:
        mAtmService.updateActivityUsageStats(this, Event.ACTIVITY_STOPPED);
        // Remove from unknown app visibility controller
        break;
    case DESTROYED:
        if (app != null && (mVisible || mVisibleRequested)) {
            mAtmService.updateBatteryStats(this, false);
        }
        mAtmService.updateActivityUsageStats(this, Event.ACTIVITY_DESTROYED);
        break;
}
```

### 22.8.2 State Transition Triggers

Each state transition is triggered by a specific event:

```mermaid
graph TD
    subgraph "Transition Triggers"
        T1["INITIALIZING -> STARTED<br/>Trigger: realStartActivityLocked()"]
        T2["STARTED -> RESUMED<br/>Trigger: completeResumeLocked()"]
        T3["RESUMED -> PAUSING<br/>Trigger: TaskFragment.startPausing()"]
        T4["PAUSING -> PAUSED<br/>Trigger: completePause()"]
        T5["PAUSED -> STOPPING<br/>Trigger: stopIfPossible()"]
        T6["STOPPING -> STOPPED<br/>Trigger: activityStopped()"]
        T7["* -> FINISHING<br/>Trigger: finishIfPossible()"]
        T8["FINISHING -> DESTROYING<br/>Trigger: destroyIfPossible()"]
        T9["DESTROYING -> DESTROYED<br/>Trigger: destroyed()"]
    end
```

### 22.8.3 Battery and Usage Stats Integration

Notice how `setState()` updates battery stats on every RESUMED/PAUSED
transition. This is how Android tracks per-app power consumption for
activities. The call to `updateBatteryStats(this, true)` on RESUMED marks
the beginning of foreground usage, and `updateBatteryStats(this, false)` on
PAUSED marks the end.

Similarly, `updateActivityUsageStats()` feeds data to the UsageStatsManager,
which apps can query to understand usage patterns.

---

## 22.9 Advanced: The resumeTopActivity Pipeline

### 22.9.1 The Recursive Resume Pattern

Resuming activities is one of the most complex operations in the framework.
The entry point is `Task.resumeTopActivityUncheckedLocked()`:

```java
// frameworks/base/services/core/java/com/android/server/wm/Task.java, line 5632
boolean resumeTopActivityUncheckedLocked(ActivityRecord prev, ActivityOptions options,
        boolean deferPause) {
```

This method has re-entrancy protection:

```java
// line 297: Guard against recursive calls
boolean mInResumeTopActivity = false;
```

The flow descends through the task hierarchy:

```mermaid
sequenceDiagram
    participant RWC as RootWindowContainer
    participant DC as DisplayContent
    participant TDA as TaskDisplayArea
    participant Task as Task (root)
    participant LeafTask as Task (leaf)
    participant TF as TaskFragment
    participant AR as ActivityRecord
    participant ATS as ActivityTaskSupervisor

    RWC->>DC: resumeFocusedTasksTopActivities()
    DC->>TDA: getFocusedRootTask()
    TDA->>Task: resumeTopActivityUncheckedLocked()
    Note over Task: Check mInResumeTopActivity guard
    Task->>Task: resumeTopActivityInnerLocked()
    Task->>LeafTask: iterate children
    LeafTask->>TF: resumeTopActivity()
    TF->>AR: Find topRunningActivity()
    alt Activity already resumed
        TF-->>Task: false (nothing to do)
    else Activity needs resume
        TF->>AR: Check if process exists
        alt Process alive
            TF->>AR: makeActiveIfNeeded()
            Note over TF: scheduleTransactionItem(ResumeActivityItem)<br/>via ClientLifecycleManager
        else Process dead
            TF->>ATS: startSpecificActivity(r, ...)
            Note over ATS: Will fork via Zygote
        end
    end
```

### 22.9.2 Pause-Before-Resume Protocol

Before a new activity can resume, the currently resumed activity must be
paused. This is the "pause-before-resume" protocol:

```mermaid
sequenceDiagram
    participant Framework as Framework (system_server)
    participant OldApp as Old Activity (App Process A)
    participant NewApp as New Activity (App Process B)

    Framework->>Framework: "TaskFragment.schedulePauseActivity(prev, userLeaving, ...)"
    Framework->>OldApp: "scheduleTransactionItem(PauseActivityItem)<br/>via ClientLifecycleManager"
    Note over OldApp: Activity.onPause() executes
    OldApp->>Framework: activityPaused(token)
    Note over Framework: TaskFragment.completePause()<br/>Old activity now PAUSED

    Framework->>Framework: resumeTopActivityInnerLocked()
    alt New process exists
        Framework->>NewApp: scheduleTransactionItem(ResumeActivityItem)
        Note over Framework: via ClientLifecycleManager
        Note over NewApp: Activity.onResume() executes
        NewApp->>Framework: activityResumed(token)
    else New process needs start
        Framework->>Framework: startSpecificActivity()
        Note over Framework: Fork process via Zygote<br/>Wait for attachApplication()<br/>Then schedule launch
    end
```

The pause timeout is critical: if the old activity does not respond to
`activityPaused()` within `PAUSE_TIMEOUT` (500ms), the framework forcibly
completes the pause and proceeds. This prevents a hung app from blocking
all task switches.

### 22.9.3 The Idle Timeout

After an activity launches, the framework waits for it to report idle. The
`ActivityTaskSupervisor` manages this:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityTaskSupervisor.java, line 198
private static final int IDLE_TIMEOUT = 10 * 1000 * Build.HW_TIMEOUT_MULTIPLIER;
```

If an activity does not report idle within 10 seconds, the framework proceeds
without it. This timeout is the backstop that prevents a misbehaving app from
permanently blocking the activity lifecycle.

---

## 22.10 Advanced: recycleTask() and Intent Flag Processing

### 22.10.1 recycleTask() Logic

When `startActivityInner()` finds an existing task to reuse (via
`resolveReusableTask()` or `computeTargetTask()`), it calls `recycleTask()`:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityStarter.java, line 2631
int recycleTask(Task targetTask, ActivityRecord targetTaskTop, Task reusedTask,
        NeededUriGrants intentGrants) {
    // Should not recycle task from a different user
    if (targetTask.mUserId != mStartActivity.mUserId) {
        mTargetRootTask = targetTask.getRootTask();
        mAddingToTask = true;
        return START_SUCCESS;
    }

    if (reusedTask != null) {
        if (targetTask.intent == null) {
            // Assign base intent from affinity-based movement
            targetTask.setIntent(mStartActivity);
        }
        // Handle FLAG_ACTIVITY_TASK_ON_HOME
    }
```

Key operations in `recycleTask()`:

1. **User check** -- Rejects cross-user task recycling
2. **Intent assignment** -- Sets the task's base intent if it was moved by affinity
3. **Power mode** -- Starts power mode for the launch
4. **Target root task** -- Positions the task in the hierarchy
5. **`START_FLAG_ONLY_IF_NEEDED`** -- Short-circuits if the activity is
   already at the top
6. **Flag compliance** -- Processes `CLEAR_TOP`, `SINGLE_TOP`, etc.
7. **Starting window** -- Shows splash screen if the task moved to front
8. **Dream dismissal** -- Wakes the screen if launching over a dream

The return value indicates what happened:

```java
return mMovedToFront ? START_TASK_TO_FRONT : START_DELIVERED_TO_TOP;
```

### 22.10.2 Flag Processing: CLEAR_TOP and SINGLE_TOP

The `complyActivityFlags()` method processes the rich set of Intent flags.
The most commonly encountered combinations:

| Flags | Effect |
|-------|--------|
| `NEW_TASK` | Create or find a task with matching affinity |
| `NEW_TASK + CLEAR_TASK` | Clear the task and start fresh |
| `NEW_TASK + CLEAR_TOP` | Remove everything above the target activity |
| `SINGLE_TOP` | Reuse if already at top, call onNewIntent() |
| `REORDER_TO_FRONT` | Move existing activity to top of task |
| `NEW_DOCUMENT` | Create a new document task (multi-instance) |
| `MULTIPLE_TASK` | Always create a new task (with NEW_TASK) |
| `LAUNCH_ADJACENT` | Launch in adjacent split-screen window |
| `NO_ANIMATION` | Suppress transition animation |

### 22.10.3 The deliverNewIntent Mechanism

When an existing activity receives a new intent (e.g., singleTop or
singleTask re-delivery), the framework uses `deliverNewIntentLocked()`
(`ActivityRecord.java`, line 5082):

```mermaid
sequenceDiagram
    participant AS as ActivityStarter
    participant AR as ActivityRecord
    participant CLM as ClientLifecycleManager
    participant App as App Process

    AS->>AR: deliverNewIntentLocked(callingUid, intent, intentGrants, ...)
    AR->>AR: Grant URI permissions from intent
    alt RESUMED, PAUSED, or top while sleeping (and attached)
        AR->>CLM: scheduleTransactionItem(NewIntentItem)
        CLM->>App: schedule(ClientTransaction)
        App->>App: Activity.onNewIntent(intent)
    else Not currently visible
        AR->>AR: addNewIntentLocked(intent) -- queued for next resume
    end
```

In Android 17 the method delivers the intent immediately, in a `NewIntentItem`
transaction. It does this only when the activity is `RESUMED`, `PAUSED`, or the
top activity behind the lock screen, and is attached to its process.
Otherwise the intent is queued via `addNewIntentLocked()` and delivered the
next time the activity resumes. The `NewIntentItem` carries a `resume` flag so
the client returns to `RESUMED` only if it was already resumed, avoiding spurious
extra lifecycle callbacks.

---

## 22.11 Advanced: Multi-Window and TaskFragment Architecture

### 22.11.1 TaskFragment: The Embedding Container

Modern Android supports activity embedding, where multiple activities can
be displayed side-by-side within a single task. This is managed through
`TaskFragment`:

```java
// frameworks/base/services/core/java/com/android/server/wm/TaskFragment.java, line 123
class TaskFragment extends WindowContainer<WindowContainer> {
```

A `TaskFragment` is positioned between `Task` and `ActivityRecord` in the
hierarchy. A single `Task` can contain multiple `TaskFragment` objects, each
hosting one or more activities:

```mermaid
graph TB
    Task["Task"]
    TF1["TaskFragment (Left)"]
    TF2["TaskFragment (Right)"]
    Task --> TF1
    Task --> TF2
    AR1["ActivityRecord A"]
    AR2["ActivityRecord B"]
    TF1 --> AR1
    TF2 --> AR2
```

### 22.11.2 The TaskFragmentOrganizer

Third-party libraries (like the AndroidX Activity Embedding library) interact
with the framework through the `TaskFragmentOrganizer` API. This allows apps
to:

1. Create `TaskFragment` containers within their tasks
2. Specify how activities should be distributed across fragments
3. Define split ratios and layout rules
4. Handle configuration changes in the embedding layout

```mermaid
sequenceDiagram
    participant App as App (Jetpack Library)
    participant TFO as TaskFragmentOrganizer
    participant WME as WindowOrganizerController
    participant Task as Task

    App->>TFO: registerOrganizer()
    TFO->>WME: Register via Binder
    App->>TFO: createTaskFragment(token, ...)
    TFO->>WME: applyTransaction(WindowContainerTransaction)
    WME->>Task: Create TaskFragment as child
    App->>TFO: startActivityInTaskFragment(tf, intent)
    TFO->>WME: OP_TYPE_START_ACTIVITY_IN_TASK_FRAGMENT
    WME->>Task: Start activity in specified TaskFragment
```

### 22.11.3 Embedding Check Results

When starting an activity in a TaskFragment, the system checks compatibility:

```java
// TaskFragment.java, lines 155-175
static final int EMBEDDING_ALLOWED = 0;
static final int EMBEDDING_DISALLOWED_UNTRUSTED_HOST = 1;
static final int EMBEDDING_DISALLOWED_MIN_DIMENSION_VIOLATION = 2;
static final int EMBEDDING_DISALLOWED_NEW_TASK = 3;
```

These checks prevent:

- Untrusted apps from embedding activities that disallow untrusted embedding
- Activities from being embedded in containers too small for their minimum
  dimensions
- Activities that are started on a new task from being embedded

### 22.11.4 Split-Screen and Freeform Windows

Split-screen mode is implemented using the windowing mode system:

```java
// WindowConfiguration windowing modes
WINDOWING_MODE_UNDEFINED = 0;
WINDOWING_MODE_FULLSCREEN = 1;
WINDOWING_MODE_PINNED = 2;         // Picture-in-Picture
WINDOWING_MODE_FREEFORM = 5;       // Desktop-like floating
WINDOWING_MODE_MULTI_WINDOW = 6;   // Generic multi-window
```

Each task has a windowing mode that determines how it is laid out on screen.
The system coordinates these modes through the `TaskDisplayArea`:

```mermaid
graph TB
    TDA["TaskDisplayArea"]

    subgraph "Fullscreen Tasks"
        T1["Task 1 (FULLSCREEN)"]
    end

    subgraph "Split Tasks"
        T2["Task 2 (MULTI_WINDOW)"]
        T3["Task 3 (MULTI_WINDOW)"]
    end

    subgraph "Floating"
        T4["Task 4 (FREEFORM)"]
        T5["Task 5 (PINNED/PiP)"]
    end

    TDA --> T1
    TDA --> T2
    TDA --> T3
    TDA --> T4
    TDA --> T5
```

---

## 22.12 Advanced: The Starting Window (Splash Screen)

### 22.12.1 Purpose and Types

An activity is launching and has not yet drawn its first frame. In this case, the
system can display a "starting window" (splash screen) to give immediate
visual feedback. There are two types:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityRecord.java, lines 404-406
static final int STARTING_WINDOW_TYPE_NONE = 0;
static final int STARTING_WINDOW_TYPE_SNAPSHOT = 1;
static final int STARTING_WINDOW_TYPE_SPLASH_SCREEN = 2;
```

- **SNAPSHOT** -- Uses a cached screenshot of the activity from a previous
  run. This provides the most seamless experience for task switches.
- **SPLASH_SCREEN** -- Shows a themed splash screen based on the activity's
  theme colors and icon.

### 22.12.2 Starting Window Flow

```mermaid
sequenceDiagram
    participant AS as ActivityStarter
    participant AR as ActivityRecord
    participant SSC as StartingSurfaceController
    participant Shell as SystemUI/Shell
    participant WMS as WMS

    AS->>AR: showStartingWindow(taskSwitch)
    AR->>AR: Decide: snapshot or splash?

    alt Snapshot available
        AR->>SSC: createTaskSnapshotSurface(activityRecord, snapshot)
        SSC->>Shell: Request snapshot window
        Shell->>WMS: addWindow(TYPE_APPLICATION_STARTING)
        WMS->>WMS: activity.attachStartingWindow(win)
    else Splash screen
        AR->>SSC: createSplashScreenStartingSurface(activityRecord, theme)
        SSC->>Shell: Request splash screen
        Shell->>Shell: Inflate themed splash layout
        Shell->>WMS: addWindow(TYPE_APPLICATION_STARTING)
    end

    Note over AR: App process starts, draws first frame
    AR->>AR: onFirstWindowDrawn()
    AR->>AR: removeStartingWindow()
    AR->>WMS: Remove starting window
```

### 22.12.3 Starting Window in addWindowInner()

When the starting window is added to WMS, it gets special handling:

```java
// WindowManagerService.java, in addWindowInner() (line 2119)
if (type == TYPE_APPLICATION_STARTING && activity != null) {
    activity.attachStartingWindow(win);
    ProtoLog.v(WM_DEBUG_STARTING_WINDOW, "addWindow: %s startingWindow=%s",
            activity, win);
}
```

The `attachStartingWindow()` method stores the reference in `mStartingWindow`
on the `ActivityRecord`, and the window is removed once the real content
window has drawn.

---

## 22.13 Advanced: The Window Layout Engine

### 22.13.1 WindowSurfacePlacer

The `WindowSurfacePlacer` is the engine that drives window layout:

```java
// frameworks/base/services/core/java/com/android/server/wm/WindowSurfacePlacer.java, line 112
final void performSurfacePlacement() {
    performSurfacePlacement(false /* force */);
}
```

The layout loop:

#### `WindowSurfacePlacer` Layout Loop

```mermaid
flowchart TD
    Request["requestTraversal()"] --> Schedule["Post to Handler"]
    Schedule --> Check["performSurfacePlacementIfScheduled()"]
    Check --> Loop["performSurfacePlacementLoop()"]
    Loop --> BeginTrace["Trace: performSurfacePlacement"]

    BeginTrace --> RootPerform["mService.mRoot.performSurfacePlacement()"]
    RootPerform --> LayoutAll["Layout all DisplayContent"]
    LayoutAll --> ApplyChanges["Apply surface transactions"]
    ApplyChanges --> CheckPending{"Pending changes?"}
    CheckPending -->|Yes| Loop
    CheckPending -->|No| Done["Layout complete"]

    Done --> EndTrace["End trace"]
```

Layout changes cascade: updating one window's layout triggers changes
in another. To handle this, the traversal is re-requested up to 6 times
(`++mLayoutRepeatCount < 6`). After that, WMS gives up and logs "Performed 6
layouts in a row. Skipping". `LAYOUT_REPEAT_THRESHOLD` (4) never bounds the
loop; it is only the debug-logging threshold at which `debugLayoutRepeats()`
starts emitting "Layouts looping" log lines.

### 22.13.2 Display Policy

Each `DisplayContent` has a `DisplayPolicy` that enforces platform-specific
layout rules:

- Status bar position and size
- Navigation bar position and size
- System gesture regions
- Cutout/notch avoidance zones
- IME (Input Method Editor) placement

The `DisplayPolicy` is consulted during `addWindow()`:

```java
// WMS.addWindow(), around line 1945
displayPolicy.adjustWindowParamsLw(win, win.mAttrs);
// ...
res = displayPolicy.validateAddingWindowLw(attrs, callingPid, callingUid);
```

And during layout:

```java
// in addWindowInner()
displayPolicy.addWindowLw(win, attrs);
```

---

## 22.14 Advanced: Configuration Change Propagation

### 22.14.1 Configuration Hierarchy

Configuration changes (screen rotation, font scale, locale, density, etc.)
propagate through the `WindowContainer` hierarchy using the
`ConfigurationContainer` base class:

```mermaid
graph TB
    Global["Global Configuration<br/>(device-level)"]
    Display["Display Override Config<br/>(per-display density, etc.)"]
    Task["Task Config<br/>(windowing bounds)"]
    Activity["Activity Config<br/>(theme, local overrides)"]

    Global --> Display
    Display --> Task
    Task --> Activity

    Note1["Each level can override<br/>specific config fields"]
```

When the global configuration changes (e.g., screen rotation), the change
propagates top-down through the hierarchy:

```mermaid
sequenceDiagram
    participant ATMS
    participant RWC as RootWindowContainer
    participant DC as DisplayContent
    participant Task
    participant AR as ActivityRecord
    participant App as App Process

    Note over ATMS: updateConfigurationLocked(newConfig)
    ATMS->>RWC: onConfigurationChanged(newConfig)
    RWC->>DC: onConfigurationChanged()
    DC->>Task: onConfigurationChanged()
    Task->>AR: onConfigurationChanged()
    AR->>AR: shouldRelaunchLocked()?

    alt Activity handles config change
        AR->>App: scheduleTransaction(ActivityConfigurationChangeItem)
        App->>App: onConfigurationChanged(newConfig)
    else Activity needs relaunch
        AR->>App: scheduleTransaction(DestroyActivityItem)
        Note over App: onDestroy()
        AR->>App: scheduleTransaction(LaunchActivityItem)
        Note over App: onCreate() with saved state
    end
```

### 22.14.2 Merged Configuration

Each `WindowContainer` computes a "merged configuration" that combines
its parent's configuration with its own overrides:

```java
// ConfigurationContainer.java
Configuration getMergedOverrideConfiguration() {
    // Returns the combination of all ancestor overrides + this container's overrides
}
```

This allows each level to customize specific fields:

- **Display**: May override density for external displays
- **Task**: Overrides bounds for freeform/split windows
- **Activity**: May override orientation, smallest screen width

### 22.14.3 Activity Relaunch Decision

The `shouldRelaunchLocked()` check compares the old and new configurations
to determine if the activity can handle the change:

```java
// Simplified logic
int changes = oldConfig.diff(newConfig);
int handledChanges = activityInfo.getRealConfigChanged();
boolean needsRelaunch = (changes & ~handledChanges) != 0;
```

If the activity declared `android:configChanges` in its manifest for the
changed configuration fields, it receives `onConfigurationChanged()` instead
of being destroyed and recreated.

**Android 17: fewer default relaunches.** Once the
`enable_less_activity_recreation_on_config_change` flag is on, the system does
not recreate an activity by default for a set of low-impact configuration
changes. These are `CONFIG_KEYBOARD`, `CONFIG_KEYBOARD_HIDDEN`,
`CONFIG_NAVIGATION`, `CONFIG_TOUCHSCREEN`, and `CONFIG_COLOR_MODE`. Before this
change an app had to list each of these in `android:configChanges` to avoid a
relaunch. Now the no-relaunch behavior is the default. An app opts *back into*
recreation with the new `android:recreateOnConfigChanges` manifest attribute.

The attribute is parsed alongside `configChanges`. At parse time the effective
handled-config mask is
`configChanges | ((~recreateOnConfigChanges) & RECREATE_ON_CONFIG_CHANGES_MASK)`,
so any bit the app did *not* name in `recreateOnConfigChanges` is treated as
handled (no relaunch).

```java
// frameworks/base/core/java/com/android/internal/pm/pkg/component/ParsedActivityUtils.java
public static final int RECREATE_ON_CONFIG_CHANGES_MASK =
        ActivityInfo.CONFIG_MCC | ActivityInfo.CONFIG_MNC
                | (shouldSkipActivityRecreationOnConfigChange() ? (ActivityInfo.CONFIG_KEYBOARD
                | ActivityInfo.CONFIG_KEYBOARD_HIDDEN | ActivityInfo.CONFIG_NAVIGATION
                | ActivityInfo.CONFIG_TOUCHSCREEN | ActivityInfo.CONFIG_COLOR_MODE)
                : 0);
```

`shouldSkipActivityRecreationOnConfigChange()` gates the new bits on two things:
the window flag `enable_less_activity_recreation_on_config_change` and the
compat change `ActivityInfo.SKIP_ACTIVITY_RECREATION_ON_CONFIG_CHANGE`
(`454795633L`). The compat change carries no `@EnabledAfter`/`@EnabledSince`
annotation, so it is *not* target-SDK gated. With the flag on, the new
no-relaunch default applies to all apps regardless of target SDK. It is,
however, declared `@Overridable`, so it can be disabled per app -- unlike the
SDK-37-gated `DISABLE_OPT_OUT_UNIVERSAL_RESIZABLE_BY_DEFAULT` described in
22.32.5. The `CONFIG_MCC`/`CONFIG_MNC` defaults predate this and apply
regardless.

`CONFIG_UI_MODE` is deliberately *not* in this mask. Desk docking is handled by
a separate runtime path on the client. When a configuration change arrives,
`ActivityThread.handleActivityConfigurationChanged()` calls
`shouldSkipActivityRelaunchWhenDocking()` and `onlyDeskInUiModeChanged()`. If the
only `uiMode` change is into or out of `UI_MODE_TYPE_DESK`, it ORs
`CONFIG_UI_MODE` into the activity's `handledConfigChanges` for that one
decision. Then the activity gets `onConfigurationChanged()` instead of a
relaunch. This is a
per-event runtime suppression in the client process, not a parse-time mask bit,
so it stays independent of `recreateOnConfigChanges`.

There is a correctness guard on the server side.
`AppCompatRecreateOnConfigChangePolicy` (in the `wm` package) inspects the
package's resources. It re-adds a config bit to the recreate mask when the app
actually ships alternate resources qualified by that config. It only ever
re-adds the five bits the skip set covers. So it looks for the matching
qualifiers: a keyboard-hidden directory like `-keyshidden`, or a color-mode one
like `-widecg`. (`-night` is a `uiMode` qualifier, not `colorMode`, so it does
not trigger this policy.)

The reasoning is as follows. An activity that loads
keyboard- or color-mode-specific resources still needs a fresh `onCreate()` to
pick up the right ones. So the relaunch is skipped only when there is nothing
config-specific to reload.

**Source:** `frameworks/base/core/res/res/values/attrs_manifest.xml` (the
`recreateOnConfigChanges` attr), `frameworks/base/core/java/android/content/pm/ActivityInfo.java`,
`frameworks/base/services/core/java/com/android/server/wm/AppCompatRecreateOnConfigChangePolicy.java`,
`frameworks/base/core/java/android/app/ActivityThread.java` (the desk-docking
runtime suppression, `shouldSkipActivityRelaunchWhenDocking()` /
`onlyDeskInUiModeChanged()`).

---

## 22.15 Advanced: ANR Detection in the Activity System

### 22.15.1 ANR (Application Not Responding) Triggers

ANR detection in the activity system occurs at several points:

1. **Input dispatch timeout** -- Default 5 seconds for focused window
2. **Broadcast timeout** -- 10s foreground, 60s background
3. **Service timeout** -- 20s foreground, 200s background
4. **Content provider timeout** -- Published within 10s of process start

For activities specifically, the key timeouts are:

```java
// ActivityRecord.java
private static final int PAUSE_TIMEOUT = 500;      // ms
private static final int STOP_TIMEOUT = 11 * 1000;  // ms
private static final int DESTROY_TIMEOUT = 10 * 1000; // ms

// ActivityManagerService.java
static final int PROC_START_TIMEOUT = 10 * 1000 * Build.HW_TIMEOUT_MULTIPLIER;
static final int BIND_APPLICATION_TIMEOUT = 15 * 1000 * Build.HW_TIMEOUT_MULTIPLIER;

// ActivityTaskManagerService.java
static final long INSTRUMENTATION_KEY_DISPATCHING_TIMEOUT_MILLIS = 60 * 1000;

// ActivityTaskSupervisor.java
private static final int IDLE_TIMEOUT = 10 * 1000 * Build.HW_TIMEOUT_MULTIPLIER;
```

### 22.15.2 Input ANR Flow

```mermaid
sequenceDiagram
    participant Input as InputDispatcher (native)
    participant WMS
    participant AMS
    participant App

    Input->>App: Dispatch input event
    Note over Input: Start 5s timer
    Input->>Input: Wait for finish signal

    alt App responds in time
        App->>Input: finishInputEvent()
        Note over Input: Cancel timer
    else Timeout (5s)
        Input->>WMS: notifyWindowUnresponsive(token, pid, timeoutRecord)
        Note over WMS: InputManagerCallback -> AnrController
        WMS->>AMS: inputDispatchingTimedOut()
        AMS->>AMS: Collect stack traces
        AMS->>AMS: Show ANR dialog
        Note over AMS: User can: Wait / Close / Report
    end
```

### 22.15.3 The AnrController

ATMS keeps a list of registered `android.app.AnrController` objects:

```java
// ActivityTaskManagerService.java, line 605
@GuardedBy("itself")
private final List<AnrController> mAnrController = new ArrayList<>();
```

`android.app.AnrController` is an interface for delaying or suppressing the
ANR dialog for a package (`getAnrDelayMillis()`, `onAnrDelayStarted()`,
`onAnrDelayCompleted()`), registered via
`ActivityManagerInternal.registerAnrController()`. The in-tree example is
`StorageManagerService`'s `ExternalStorageServiceAnrController`, which holds
off the dialog while an external-storage session is unresponsive. Do not
confuse it with the identically named `com.android.server.wm.AnrController`
(WMS's `mAnrController` field), a separate class that routes input-dispatch
timeouts as shown in the diagram above.

---

## 22.16 Advanced: Lock Task Mode

### 22.16.1 Overview

Lock Task Mode restricts the device to a set of whitelisted tasks. This is
used for kiosk-mode applications, enterprise device management, and
educational deployments.

```java
// ActivityTaskManagerService.java, line 543
private LockTaskController mLockTaskController;
```

### 22.16.2 Lock Task Levels

```java
// ActivityManager.java
LOCK_TASK_MODE_NONE = 0;     // Normal operation
LOCK_TASK_MODE_LOCKED = 1;   // Task is locked (started by app)
LOCK_TASK_MODE_PINNED = 2;   // Screen pinning (started by user)
```

### 22.16.3 Lock Task Enforcement

The `LockTaskController` enforces restrictions at multiple points:

1. **Activity start** -- `isAllowedToStart()` checks
   `isLockTaskModeViolation()`:
   ```java
   // ActivityStarter.java, in isAllowedToStart() (around line 2492)
   if (!newTask) {
       if (mService.getLockTaskController().isLockTaskModeViolation(
               targetTask, isNewClearTask)) {
           return START_RETURN_LOCK_TASK_MODE_VIOLATION;
       }
   } else {
       if (mService.getLockTaskController().isNewTaskLockTaskModeViolation(r)) {
           return START_RETURN_LOCK_TASK_MODE_VIOLATION;
       }
   }
   ```

2. **Task removal** -- Prevents removing locked tasks from recents
3. **Navigation** -- Disables Home and Recents buttons
4. **Status bar** -- Disables notification shade and quick settings

---

## 22.17 Advanced: The Recent Tasks System

### 22.17.1 RecentTasks Manager

```java
// ActivityTaskManagerService.java, line 496
private RecentTasks mRecentTasks;
```

The `RecentTasks` class maintains the ordered list of tasks shown in the
Recents (Overview) screen. It handles:

- Adding tasks when they move to the background
- Removing tasks when the user dismisses them
- Persisting tasks across reboots (for cold-start recents)
- Enforcing per-user task limits
- Managing task thumbnails (screenshots)

### 22.17.2 Task Persistence

Tasks whose root activity declares `android:persistableMode` of
`persistRootOnly` or `persistAcrossReboots` (and whose intent does not carry
`FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS`) are persisted to disk as XML in
`/data/system_ce/<userId>/recent_tasks/`. The persistence format includes:

```xml
<task
    task_id="42"
    real_activity="com.example.app/.MainActivity"
    affinity="com.example.app"
    user_id="0"
    effective_uid="10094"
    last_time_moved="1679012345678">
    <intent .../>
    <activity id="0" ...>
        <intent .../>
    </activity>
</task>
```

### 22.17.3 Task Snapshots

The system captures screenshots of tasks as they move to the background.
These snapshots are used for:

1. The Recents carousel thumbnails
2. Starting window snapshots (for fast task switching)
3. Splash screen alternatives

---

## 22.18 Advanced: Visibility Computation

### 22.18.1 ensureActivitiesVisible()

One of the most critical operations in the system is determining which
activities should be visible. This is driven by
`RootWindowContainer.ensureActivitiesVisible()`:

#### `ensureActivitiesVisible()` Occlusion Walk

```mermaid
flowchart TD
    Trigger["Activity state changed"] --> EAV["ensureActivitiesVisible()"]
    EAV --> ForEachDisplay["For each DisplayContent"]
    ForEachDisplay --> ForEachTask["For each root Task"]
    ForEachTask --> Walk["Walk task from top to bottom"]
    Walk --> CheckOcclusion{"Activity occludes<br/>below?"}
    CheckOcclusion -->|Yes| HideBelow["Make activities below invisible"]
    CheckOcclusion -->|No| ShowBelow["Activities below remain visible"]
    HideBelow --> UpdateVis["Update visibility state"]
    ShowBelow --> UpdateVis
    UpdateVis --> NotifyApps["Notify affected apps"]
```

An activity "occludes" those below it if:

- It is fullscreen (not translucent)
- It is not finishing
- It fills the entire task bounds

Translucent activities (dialogs, floating windows) allow activities behind
them to remain visible.

### 22.18.2 The occludesParent() Check

```java
// ActivityRecord.java, line 676
private boolean mOccludesParent;
```

This field is set based on:

- The activity's theme (transparent vs. opaque)
- Whether it fills the parent bounds
- Whether it has the `windowIsFloating` style attribute

In Android 17 the visibility and occlusion logic was extracted into a
dedicated `WindowContainerVisibilityHelper` interface
(`frameworks/base/services/core/java/com/android/server/wm/WindowContainerVisibilityHelper.java`).
It centralizes three computations that were scattered before. They are the
visibility state of a `TaskFragment` (`getTaskFragmentVisibility()`), whether an
`ActivityRecord` should be visible (`shouldActivityBeVisible()`), and whether a
container has content that fills it. `ActivityRecord.shouldBeVisible()` and
`TaskFragment.getVisibility()` now delegate to this helper rather than carrying
their own copies of the rules.

### 22.18.3 Visibility States for TaskFragment

```java
// TaskFragment.java
static final int TASK_FRAGMENT_VISIBILITY_VISIBLE = 0;
static final int TASK_FRAGMENT_VISIBILITY_VISIBLE_BEHIND_TRANSLUCENT = 1;
static final int TASK_FRAGMENT_VISIBILITY_INVISIBLE = 2;
```

---

## 22.19 Performance Considerations

### 22.19.1 Lock Contention

The `WindowManagerGlobalLock` is one of the most contended locks in the
system. Every Binder call to WMS and ATMS must acquire it. Strategies to
minimize contention:

1. **Keep critical sections short** -- Perform heavy computation outside the
   lock
2. **Batch surface transactions** -- Submit multiple changes in a single
   `SurfaceControl.Transaction`
3. **Defer layout** -- The `WindowSurfacePlacer` batches layout requests
4. **Lock-free reads** -- A few fields (like `mDisplayImePolicyCache` in
   WMS) are volatile so hot paths can read them without taking the lock

### 22.19.2 Process Start Optimization

Android uses several techniques to speed up process creation:

1. **Zygote pre-fork** -- The Zygote preloads common classes and resources
2. **USAP (Unspecialized App Process)** -- Pre-forked processes waiting to
   be specialized
3. **App Zygote** -- Per-app zygotes that cache app-specific resources
4. **WebView Zygote** -- Specialized zygote for WebView processes
5. **Process pools** -- Cached app processes can be reused

---

## 22.20 Key Interfaces and AIDL Contracts

### 22.20.1 IActivityManager

The AIDL interface that apps use to communicate with AMS:

| Method | Purpose |
|--------|---------|
| `startService()` | Start a background service |
| `bindService()` | Bind to a service |
| `broadcastIntent()` | Send a broadcast |
| `getRunningAppProcesses()` | Query running processes |
| `getMemoryInfo()` | Query system memory |
| `setProcessImportant()` | Mark process importance |
| `killBackgroundProcesses()` | Kill cached processes |

### 22.20.2 IActivityTaskManager

The AIDL interface for activity and task operations:

| Method | Purpose |
|--------|---------|
| `startActivity()` | Start an activity |
| `startActivities()` | Start multiple activities |
| `moveTaskToFront()` | Bring a task to front |
| `removeTask()` | Remove a task |
| `getRecentTasks()` | Get recent tasks list |
| `startSystemLockTaskMode()` | Enter lock task mode for a task |

Per-activity operations such as `finishActivity()` and
`enterPictureInPictureMode()` live on the separate
`IActivityClientController` interface (see Section 22.23.1).

### 22.20.3 IWindowManager

The AIDL interface for window management:

| Method | Purpose |
|--------|---------|
| `openSession()` | Create a new Session |
| `addWindow()` | (via Session) Add a window |
| `remove()` | (via Session) Remove a window |
| `relayoutWindow()` | (via Session) Update window layout |
| `captureDisplay()` | Capture display screenshot |
| `freezeRotation()` | Lock screen rotation |
| `refreshScreenCaptureDisabled()` | Re-apply the DPM screen-capture policy |

### 22.20.4 IApplicationThread

The callback interface that the system uses to drive the app process:

| Method | Purpose |
|--------|---------|
| `scheduleTransaction()` | Execute lifecycle transaction |
| `scheduleTrimMemory()` | Request memory trim |
| `scheduleBindService()` | Bind to a service |
| `scheduleReceiver()` | Deliver a broadcast |
| `dumpActivity()` | Dump activity state |
| `scheduleSuicide()` | Force process exit |
| `scheduleCreateService()` | Create a service |

---

## 22.21 Common Debugging Patterns

### 22.21.1 Diagnosing Slow Activity Launches

1. **Check Perfetto trace** for which phase is slow:
   ```
   adb shell am start -W -S <component>
   ```
   The `-S` flag force-stops the app first for a consistent cold start.

2. **Check for lock contention** in the trace:
   Look for long `monitor contention` slices in system_server.

3. **Check process start time**:
   ```bash
   adb logcat -s ActivityManager | grep "Start proc"
   ```
   If fork time is high, check if USAP pool is configured.

4. **Check Application.onCreate()**:
   Many apps do heavy initialization here. Look for `bindApplication` duration.

### 22.21.2 Diagnosing Window Addition Failures

The `addWindow()` return codes indicate what went wrong:

| Return Code | Constant | Meaning |
|-------------|----------|---------|
| 0 | `ADD_OKAY` | Success |
| -1 | `ADD_BAD_APP_TOKEN` | Invalid token for window type |
| -2 | `ADD_BAD_SUBWINDOW_TOKEN` | Bad parent window token |
| -3 | `ADD_NOT_APP_TOKEN` | Non-activity token for app window |
| -4 | `ADD_APP_EXITING` | Activity is being removed |
| -5 | `ADD_DUPLICATE_ADD` | Window already registered |
| -6 | `ADD_STARTING_NOT_NEEDED` | Starting window not needed |
| -7 | `ADD_MULTIPLE_SINGLETON` | Multiple singletons |
| -8 | `ADD_PERMISSION_DENIED` | Insufficient permissions |
| -9 | `ADD_INVALID_DISPLAY` | Display does not exist |
| -10 | `ADD_INVALID_TYPE` | Invalid window type |
| -11 | `ADD_INVALID_USER` | Invalid user ID |

### 22.21.3 Diagnosing Activity State Issues

```bash
# Check current activity state
adb shell dumpsys activity activities | grep -E "state=|State="

# Look for stuck transitions (container hierarchy + window state)
adb shell dumpsys activity containers
adb shell dumpsys window

# Check for pending operations
adb shell dumpsys activity starter
```

### 22.21.4 Diagnosing OOM Kills

```bash
# Check recent kills
adb logcat -b events | grep "am_kill"

# Check current process priorities
adb shell dumpsys activity oom

# Check LMKD statistics
adb shell dumpsys activity lmk
```

---

## Cross-References

This chapter provides the architectural overview. The following chapters
build on these foundations:

- **Chapter 23: The Window System Deep Dive** -- Covers window layout
  computation, surface management, and the ViewRootImpl rendering pipeline.
  It also covers insets handling and the shell transitions system introduced in
  Android 13+.

- **Chapter 24: Display and Compositor Pipeline** -- Covers SurfaceFlinger
  internals, hardware composition, multi-display support, virtual displays,
  and the HWC (Hardware Composer) HAL interface.

The relationship between these three chapters:

```mermaid
graph TB
    Ch22["Chapter 22<br/>Activity & Window Overview<br/>(This chapter)"]
    Ch23["Chapter 23<br/>Window System Deep Dive"]
    Ch24["Chapter 24<br/>Display & Compositor"]

    Ch22 -->|"Window hierarchy,<br/>addWindow flow"| Ch23
    Ch22 -->|"DisplayContent,<br/>surface basics"| Ch24
    Ch23 -->|"Surface transactions"| Ch24

    subgraph "Coverage"
        Ch15a["AMS/ATMS architecture<br/>Activity lifecycle<br/>Task hierarchy<br/>Process management<br/>startActivity pipeline"]
        Ch16a["Window layout engine<br/>ViewRootImpl<br/>Insets<br/>Shell transitions<br/>Input dispatch"]
        Ch17a["SurfaceFlinger<br/>HWC HAL<br/>VSync<br/>Buffer management<br/>Multi-display"]
    end

    Ch22 --- Ch15a
    Ch23 --- Ch16a
    Ch24 --- Ch17a

    style Ch22 fill:#e1f5fe
    style Ch23 fill:#fff3e0
    style Ch24 fill:#e8f5e9
```

---

## 22.22 Advanced: The Transition System

### 22.22.1 Shell Transitions (Android 13+)

Modern Android uses "Shell Transitions" to coordinate visual transitions
between activities, tasks, and windows. This replaced the legacy
`AppTransition` system.

```mermaid
sequenceDiagram
    participant WMCore as WM Core
    participant TC as TransitionController
    participant Shell as SystemUI Shell
    participant SF as SurfaceFlinger

    WMCore->>TC: requestStartTransition(transition)
    TC->>TC: Collect participants<br/>(opening, closing, changing)
    TC->>TC: setReady() when all collected
    TC->>Shell: onTransitionReady(TransitionInfo)
    Note over Shell: Shell decides animation type:<br/>- open/close<br/>- task switch<br/>- PiP<br/>- split-screen
    Shell->>Shell: Create and run animation
    Shell->>SF: Apply surface changes via Transaction
    Shell->>TC: finishTransition(token)
    TC->>WMCore: Clean up transition state
```

### 22.22.2 TransitionInfo

The `TransitionInfo` object passed to Shell contains:

- **Type**: OPEN, CLOSE, TO_FRONT, TO_BACK, CHANGE, PIP
- **Flags**: KEYGUARD_GOING_AWAY, IS_RECENTS, etc.
- **Changes**: List of `TransitionInfo.Change` objects, each describing
  a container that changed (with before/after state)

Each `Change` includes:

- The `WindowContainerToken`
- Start and end bounds
- Start and end rotation
- Window configuration
- Leash (SurfaceControl for the animation)

### 22.22.3 Transition Types

```java
// WindowManager.java transit types
TRANSIT_OPEN = 1;          // Activity/task opening
TRANSIT_CLOSE = 2;         // Activity/task closing
TRANSIT_TO_FRONT = 3;      // Existing task coming to front
TRANSIT_TO_BACK = 4;       // Task going to back
TRANSIT_CHANGE = 6;        // Config change (rotation, bounds)
TRANSIT_PIP = 10;          // PiP transition
TRANSIT_START_LOCK_TASK_MODE = 15; // Entering lock task mode
```

### 22.22.4 Animation Controllers

Shell provides different animation controllers for different scenarios:

```mermaid
graph TB
    Trans["Transition Ready"]
    Trans --> Type{"Transition Type?"}

    Type -->|"Open/Close"| Default["DefaultTransitionHandler<br/>Fade + scale animations"]
    Type -->|"Task Switch"| Recents["RecentsTransitionHandler<br/>Recents animation"]
    Type -->|"PiP"| PiP["PipTransition<br/>Shrink/grow to PiP window"]
    Type -->|"Split"| Split["SplitScreenTransitions<br/>Split-screen animations"]
    Type -->|"Keyguard"| KG["KeyguardTransitionHandler<br/>Lock/unlock animations"]
    Type -->|"Unfold"| Unfold["UnfoldTransitionHandler<br/>Foldable unfold animation"]
```

---

## 22.23 Advanced: Activity Client Controller

### 22.23.1 The IActivityClientController Interface

The `ActivityClientController` is the server-side endpoint for activity-level
operations initiated by the client process:

```java
// ActivityTaskManagerService.java, line 440
ActivityClientController mActivityClientController;
```

This controller handles operations like:

- `activityPaused()` -- Client reports pause completion
- `activityStopped()` -- Client reports stop completion
- `activityDestroyed()` -- Client reports destroy completion
- `activityResumed()` -- Client reports resume completion
- `finishActivity()` -- Client asks to finish an activity
- `reportSizeConfigurations()` -- Client reports supported size ranges
- `setRequestedOrientation()` -- Client requests orientation lock
- `convertToTranslucent()` -- Client becomes translucent
- `convertFromTranslucent()` -- Client becomes opaque
- `enterPictureInPictureMode()` -- Client enters PiP

### 22.23.2 The Callback Flow

```mermaid
sequenceDiagram
    participant App as App Process
    participant ACC as ActivityClientController (system_server)
    participant AR as ActivityRecord
    participant TF as TaskFragment

    Note over App: Activity.onPause() completes
    App->>ACC: activityPaused(token)
    ACC->>AR: activityPaused(false /* timeout */)
    AR->>TF: completePause(resumeNext=true, null)
    TF->>AR: setState(PAUSED, "completePausedLocked")
    TF->>TF: resumeTopActivity(...)
```

This shows how the client-driven lifecycle callbacks feed back into the
server-side state machine to trigger the next state transition.

---

## 22.24 Advanced: The ActivityTaskSupervisor

### 22.24.1 Role and Responsibilities

The `ActivityTaskSupervisor` (line 188) acts as a coordination layer between
ATMS and the container hierarchy:

```java
// frameworks/base/services/core/java/com/android/server/wm/ActivityTaskSupervisor.java, line 188
public class ActivityTaskSupervisor implements RecentTasks.Callbacks, OnRoleHoldersChangedListener {
```

Key responsibilities:

- Managing the activity idle queue
- Starting specific activities in processes
- Handling waiting activities (waiting for process start)
- Managing sleep/wake state for activities
- Coordinating with RecentTasks callbacks

### 22.24.2 The Idle Queue

After an activity starts, it must report idle within `IDLE_TIMEOUT` (10s):

```java
// line 198
private static final int IDLE_TIMEOUT = 10 * 1000 * Build.HW_TIMEOUT_MULTIPLIER;
```

The idle queue manages activities that have been launched but not yet finished
their initialization. When all activities report idle, the system can:

- Remove activities that were stopped during the launch
- Finish pending transitions
- Trim memory for backgrounded processes

### 22.24.3 The Handler

`ActivityTaskSupervisor` has its own handler for deferred operations:

```java
// line 2846
private final class ActivityTaskSupervisorHandler extends Handler {
    @Override
    public void handleMessage(Message msg) {
        synchronized (mService.mGlobalLock) {
            if (handleMessageInner(msg)) {
                return;
            }
        }
    }
}
```

Message types include:

- `IDLE_TIMEOUT_MSG` -- Activity failed to report idle
- `IDLE_NOW_MSG` -- Force idle processing
- `SLEEP_TIMEOUT_MSG` -- Sleep timeout for activities
- `LAUNCH_TIMEOUT_MSG` -- Activity failed to launch

---

## 22.25 Advanced: The ActivityStartController

### 22.25.1 Factory and Pool Pattern

The `ActivityStartController` manages the creation and recycling of
`ActivityStarter` instances:

```java
// ActivityTaskManagerService.java, line 544
private ActivityStartController mActivityStartController;
```

It provides the `obtainStarter()` method that apps interact with through
the builder pattern:

```mermaid
graph LR
    ATMS["ATMS.startActivityAsUser()"]
    ASC["ActivityStartController"]
    Factory["ActivityStarter.DefaultFactory"]
    Pool["SynchronizedPool (max 3)"]
    Starter["ActivityStarter instance"]

    ATMS -->|"getActivityStartController()"| ASC
    ASC -->|"obtainStarter()"| Factory
    Factory -->|"acquire()"| Pool
    Pool -->|"existing or new"| Starter
    Starter -->|"after execute()"| Pool
```

### 22.25.2 Builder Pattern Usage

The `ActivityStarter` uses a fluent builder pattern for configuration:

```java
// Typical usage in ATMS (simplified)
getActivityStartController().obtainStarter(intent, "startActivityAsUser")
    .setCaller(caller)
    .setCallingUid(callingUid)
    .setCallingPid(callingPid)
    .setCallingPackage(callingPackage)
    .setRealCallingUid(realCallingUid)
    .setRealCallingPid(realCallingPid)
    .setResultTo(resultTo)
    .setResultWho(resultWho)
    .setRequestCode(requestCode)
    .setStartFlags(startFlags)
    .setActivityOptions(options)
    .setUserId(userId)
    .execute();
```

Each setter returns the `ActivityStarter` instance, allowing chaining. The
`execute()` call at the end triggers the full startup pipeline.

---

## 22.26 Advanced: DisplayContent Internals

### 22.26.1 Display Content Structure

Each `DisplayContent` manages a complete display with its own:

- Window hierarchy (organized into DisplayAreas)
- Input dispatcher configuration
- Focus tracking
- Wallpaper controller
- IME controller
- Rotation controller

```java
// frameworks/base/services/core/java/com/android/server/wm/DisplayContent.java, line 306
class DisplayContent extends RootDisplayArea
        implements WindowManagerPolicy.DisplayContentInfo {
```

### 22.26.2 Key DisplayContent Fields

| Field | Purpose |
|-------|---------|
| `mDisplayInfo` | Physical display properties (size, density, refresh rate) |
| `getDefaultTaskDisplayArea()` | Accessor for the primary area for app tasks |
| `mDisplayPolicy` | Platform-specific layout policy |
| `mInputMonitor` | Manages input window list for InputDispatcher |
| `mCurrentFocus` | Currently focused WindowState |
| `mWallpaperController` | Wallpaper positioning and animation |
| `mImeContainer` | IME (keyboard) window management |
| `mPinnedTaskController` | PiP window management |
| `mWinAddedSinceNullFocus` | Windows added when no focus existed |

### 22.26.3 Multi-Display Support

Android supports multiple displays through multiple `DisplayContent` objects:

```mermaid
graph TB
    RWC["RootWindowContainer"]
    DC0["DisplayContent 0<br/>(Built-in screen)"]
    DC1["DisplayContent 1<br/>(HDMI output)"]
    DC2["DisplayContent 2<br/>(Virtual display)"]

    RWC --> DC0
    RWC --> DC1
    RWC --> DC2

    subgraph "Display 0 (Phone)"
        TDA0["TaskDisplayArea"]
        TDA0 --> T0["Home Task"]
        TDA0 --> T1["App Task"]
    end

    subgraph "Display 1 (External)"
        TDA1["TaskDisplayArea"]
        TDA1 --> T2["Presentation Task"]
    end

    subgraph "Display 2 (Virtual)"
        TDA2["TaskDisplayArea"]
        TDA2 --> T3["Cast Task"]
    end

    DC0 --> TDA0
    DC1 --> TDA1
    DC2 --> TDA2
```

Virtual displays are created for:

- Screen casting (Miracast, Chromecast)
- Media projection (screen recording)
- Virtual device testing
- Presentation mode

---

## 22.27 Advanced: The Input Dispatch Connection

### 22.27.1 Input Channels

When a window is added with `addWindow()`, an `InputChannel` is created if
the window accepts input:

```java
// WMS.addWindowInner(), line 2248
final boolean openInputChannels =
        (attrs.inputFeatures & INPUT_FEATURE_NO_INPUT_CHANNEL) == 0;
if (openInputChannels) {
    result.inputChannel = win.openInputChannel();
}
```

The `InputChannel` is a pair of Unix domain socket endpoints:

- **Server side** -- Held by the InputDispatcher in system_server
- **Client side** -- Sent back to the app process via the Binder call

```mermaid
graph LR
    subgraph "App Process"
        VRI["ViewRootImpl"]
        IC_C["InputChannel<br/>(client end)"]
        IER["InputEventReceiver"]
        VRI --> IC_C --> IER
    end

    subgraph "system_server"
        ID["InputDispatcher"]
        IC_S["InputChannel<br/>(server end)"]
        ID --> IC_S
    end

    IC_S <-.->|"Unix domain socket"| IC_C

    subgraph "InputFlinger (native)"
        IR["InputReader"]
        IR --> ID
    end
```

### 22.27.2 Input Focus and Window Ordering

The InputDispatcher needs to know which windows are on screen and in what
order. This is communicated through the `InputMonitor`:

```java
// Called after window changes
displayContent.getInputMonitor().setUpdateInputWindowsNeededLw();
```

The `InputMonitor` collects all visible windows and their bounds, then
sends this to the native `InputDispatcher` via `InputManagerService`.

### 22.27.3 Spy Windows and Input Features

Windows can have special input features:

```java
// WindowManager.LayoutParams (frameworks/base/core/java/android/view/WindowManager.java)
INPUT_FEATURE_NO_INPUT_CHANNEL = 1 << 0;       // No input
INPUT_FEATURE_SPY = 1 << 2;                    // Spy on input (see events but don't consume)
INPUT_FEATURE_SENSITIVE_FOR_PRIVACY = 1 << 3;  // Mark as sensitive
INPUT_FEATURE_DISPLAY_TOPOLOGY_AWARE = 1 << 4; // Cross-display topology
```

Spy windows are used by SystemUI for gesture detection (edge swipes,
notification pulldown) -- they see all input events without consuming them.

---

## 22.28 Design Patterns in the Activity/Window System

### 22.28.1 The Container Tree Pattern

The entire window hierarchy uses a tree pattern where each node:

- Has exactly one parent (except the root)
- Can have multiple children
- Propagates configuration changes top-down
- Aggregates state bottom-up (e.g., visibility)
- Owns a SurfaceControl for compositing

### 22.28.2 The Pool/Recycler Pattern

`ActivityStarter` uses object pooling to avoid allocation overhead:
```java
private SynchronizedPool<ActivityStarter> mStarterPool =
        new SynchronizedPool<>(MAX_STARTER_COUNT);
```

Similarly, `ClientTransaction` objects and various other framework objects
use recycling.

### 22.28.3 The Two-Phase Commit Pattern

Activity launches use a two-phase approach:

1. **Prepare phase**: Validate, resolve, check permissions (can fail)
2. **Commit phase**: Create task, add activity, schedule resume (should not fail)

The comment "From now on, no exceptions or errors allowed!" at line 2039 in
`addWindow()` marks the boundary between these phases.

### 22.28.4 The Deferred Execution Pattern

Many operations in WMS are deferred rather than executed immediately:

- Layout is deferred and batched via `WindowSurfacePlacer.requestTraversal()`
- Focus updates are deferred during surface placement
- Surface transactions are batched and submitted atomically

This batching improves performance by avoiding redundant work when multiple
changes happen in quick succession.

### 22.28.5 The Token Pattern

Android uses tokens extensively for security:

- **Activity tokens** -- IBinder references that prove an activity exists
- **Window tokens** -- Prove that a process is authorized to create a window
- **Session tokens** -- Per-process connection identity
- **Transition tokens** -- Track ongoing window transitions

Tokens are unforgeable Binder objects -- a process cannot create a valid token
without the system having created it first.

---

## 22.29 Glossary of Key Terms

| Term | Definition |
|------|-----------|
| **AMS** | ActivityManagerService -- manages processes, broadcasts, services |
| **ATMS** | ActivityTaskManagerService -- manages activities, tasks, recents |
| **WMS** | WindowManagerService -- manages windows, surfaces, layout |
| **ActivityRecord** | Server-side representation of a running activity |
| **Task** | A stack of activities (the "back stack") |
| **TaskFragment** | A sub-container within a task for activity embedding |
| **WindowState** | Server-side representation of a window |
| **WindowToken** | A grouping of windows belonging to the same logical entity |
| **DisplayContent** | Representation of a physical or virtual display |
| **DisplayArea** | A region within a display for organizing windows |
| **TaskDisplayArea** | The display area where app tasks live |
| **RootWindowContainer** | The root of the entire window/display hierarchy |
| **Session** | Per-process connection to WMS |
| **OOM adj** | Out-Of-Memory adjustment -- process priority for LMKD |
| **LMKD** | Low Memory Killer Daemon |
| **BAL** | Background Activity Launch -- restrictions on bg starts |
| **ProcessRecord** | AMS's per-process bookkeeping structure |
| **WindowProcessController** | ATMS's per-process tracking structure |
| **ClientTransaction** | Bundle of lifecycle callbacks sent to app process |
| **Shell Transitions** | Modern animation system for window transitions |
| **PiP** | Picture-in-Picture mode |
| **Lock Task Mode** | Kiosk mode restricting device to whitelisted tasks |
| **SurfaceControl** | Handle to a compositing surface in SurfaceFlinger |
| **InputChannel** | Socket pair for delivering input events |
| **ViewRootImpl** | Client-side root of the view/window system |
| **Zygote** | Parent process from which all app processes are forked |
| **USAP** | Unspecialized App Process -- pre-forked process pool |

---

## 22.30 Source Code Navigation Guide

For readers who want to explore the source code themselves, here is a guided
map of the key directories and their contents.

### 22.30.1 The `am` Package

```
frameworks/base/services/core/java/com/android/server/am/
    ActivityManagerService.java    -- Main AMS class
    ProcessList.java               -- Process management + OOM adj values
    ProcessRecord.java             -- Per-process bookkeeping
    psc/OomAdjuster.java           -- OOM adjustment computation (abstract)
    psc/OomAdjusterImpl.java       -- OOM adjustment implementation
    psc/ProcessStateController.java -- Process state coordination
    psc/Constants.java             -- Process state controller constants
    CachedAppOptimizer.java        -- Freezer + compaction
    MemoryLimiter.java             -- Cgroup memory limits + budgets
    MemoryBudgetService.java       -- Dynamic memory budget binder service
    ManifestMemoryBudgets.java     -- Manifest-declared memory budgets
    ProcessStateDataSource.java    -- Perfetto trace-stop state dumps
    ProcStatsUpdaterImpl.java      -- Offloaded association stats updates
    ActiveServices.java            -- Service lifecycle management
    BroadcastQueue.java            -- Broadcast dispatch
    BroadcastController.java       -- Broadcast coordination
    ContentProviderHelper.java     -- Content provider tracking
    ActivityManagerDebugConfig.java -- Debug flag configuration
    ActivityManagerConstants.java  -- Tunable constants
    UidRecord.java                 -- Per-UID state tracking
    PendingIntentRecord.java       -- Pending intent storage
    HostingRecord.java             -- Process hosting information
```

### 22.30.2 The `wm` Package (Activity/Window)

```
frameworks/base/services/core/java/com/android/server/wm/
    ActivityTaskManagerService.java  -- Main ATMS class
    WindowManagerService.java        -- Main WMS class
    ActivityStarter.java             -- Activity launch pipeline
    ActivityRecord.java              -- Per-activity state
    Task.java                        -- Task (back stack)
    TaskFragment.java                -- Activity embedding container
    WindowState.java                 -- Per-window state
    WindowContainer.java             -- Base hierarchy class
    WindowToken.java                 -- Window grouping token
    RootWindowContainer.java         -- Hierarchy root
    DisplayContent.java              -- Per-display state
    DisplayArea.java                 -- Display area abstraction
    TaskDisplayArea.java             -- App task area
    ActivityTaskSupervisor.java      -- Activity coordination
    ActivityStartController.java     -- Starter factory
    ActivityStartInterceptor.java    -- Launch interception
    BackgroundActivityStartController.java -- BAL enforcement
    RecentTasks.java                 -- Recent tasks list
    LockTaskController.java          -- Lock task mode
    KeyguardController.java          -- Lock screen interaction
    Session.java                     -- Per-process WMS connection
    DisplayPolicy.java               -- Display layout policy
    WindowSurfacePlacer.java         -- Layout engine
    InputMonitor.java                -- Input dispatch configuration
    TransitionController.java        -- Shell transitions
    BackNavigationController.java    -- Predictive back gesture
    ClientLifecycleManager.java      -- Lifecycle callback dispatch
    WindowManagerConstants.java      -- Tunable WM constants
    SensitiveContentPackages.java    -- Privacy-sensitive content tracking
    StartingSurfaceController.java   -- Splash screen management
    AppCompatController.java         -- App compatibility
    LaunchParamsController.java      -- Launch positioning
    WindowManagerNativeService.java -- Standalone window_native service
    FocusNotificationController.java -- Per-display focus listener dispatch
    WindowProcessController.java     -- ATMS's per-process state
```

### 22.30.3 Client-Side Code

```
frameworks/base/core/java/android/app/
    Activity.java                    -- The Activity base class
    ActivityThread.java              -- Main thread of app process
    Instrumentation.java             -- Activity instrumentation
    ClientTransactionHandler.java    -- Handles lifecycle transactions
    servertransaction/
        ClientTransaction.java       -- Transaction container
        LaunchActivityItem.java      -- Launch callback
        ResumeActivityItem.java      -- Resume request
        PauseActivityItem.java       -- Pause request
        StopActivityItem.java        -- Stop request
        DestroyActivityItem.java     -- Destroy request
        NewIntentItem.java           -- New intent delivery
        TransactionExecutor.java     -- Executes transactions

frameworks/base/core/java/android/view/
    WindowManager.java               -- Window management API
    WindowManagerGlobal.java         -- Global window tracking (client)
    WindowManagerImpl.java           -- Per-context implementation
    ViewRootImpl.java                -- Root of client view hierarchy
    IWindowManager.aidl              -- WMS Binder interface
    IWindowSession.aidl              -- Session Binder interface
    IWindow.aidl                     -- Client window callback
    SurfaceControl.java              -- Surface management API
```

### 22.30.4 Key AIDL Files

```
frameworks/base/core/java/android/app/
    IActivityManager.aidl            -- AMS interface
    IActivityTaskManager.aidl        -- ATMS interface
    IApplicationThread.aidl          -- Callback to app process

frameworks/base/core/java/android/view/
    IWindowManager.aidl              -- WMS interface
    IWindowSession.aidl              -- Per-process session
    IWindow.aidl                     -- Per-window callback
```

### 22.30.5 Reading Order for New Contributors

If you are new to this codebase, we recommend reading files in this order:

1. **Start with the hierarchy**: `WindowContainer.java` (base class) ->
   `WindowToken.java` -> `ActivityRecord.java` (the key entity)

2. **Understand the container tree**: `RootWindowContainer.java` ->
   `DisplayContent.java` -> `TaskDisplayArea.java` -> `Task.java`

3. **Follow a startActivity call**: `ActivityTaskManagerService.java`
   (`startActivityAsUser`) -> `ActivityStarter.java` (`execute()` ->
   `executeRequest()` -> `startActivityInner()`)

4. **Follow a window addition**: `Session.java` (`addToDisplay()`) ->
   `WindowManagerService.java` (`addWindow()`)

5. **Understand process management**: `ProcessList.java` (OOM adj values,
   `startProcessLocked()`) -> `ProcessRecord.java`

---

## 22.31 Frequently Asked Questions

### Q: Why are AMS and ATMS separate services instead of one?

**A**: The split serves both software engineering and runtime goals. The
monolithic AMS was large and mixed concerns: process lifetime
management (CPU, memory, OOM) with UI-centric activity management (tasks,
stacks, transitions). Separating them:

- Reduces complexity of each individual class
- Allows ATMS to share the WM lock (eliminating cross-lock deadlocks)
- Makes the activity/window coupling explicit in the package structure
- Enables independent testing of process vs. activity management

### Q: Why does ATMS live in the `wm` package instead of `am`?

**A**: ATMS must hold the same lock as WMS because activity and window
operations are tightly coupled. Placing ATMS in the `wm` package makes this
coupling explicit and avoids unnecessary cross-package dependencies.

### Q: How does the system decide whether to create a new task or reuse one?

**A**: The decision tree in `ActivityStarter.startActivityInner()` considers:

1. The `FLAG_ACTIVITY_NEW_TASK` flag
2. The activity's `launchMode` (standard, singleTop, singleTask, singleInstance)
3. The source activity's launch mode
4. Whether an explicit `inTask` was specified
5. Task affinity matching (via `resolveReusableTask()`)
6. The `FLAG_ACTIVITY_CLEAR_TOP` and `FLAG_ACTIVITY_CLEAR_TASK` flags

### Q: What happens if an activity does not respond to `onPause()`?

**A**: The `PAUSE_TIMEOUT` (500ms) fires. The framework calls
`TaskFragment.completePause()` with `resumeNext=true`, which forcibly considers
the pause complete and proceeds to resume the next activity. The slow app
may later receive an ANR if it is also not responding to input events.

### Q: How does the system decide which process to kill under memory pressure?

**A**: The `OomAdjuster` computes an `oom_score_adj` for each process based on
what it is doing (running a foreground activity, a visible activity, a service,
nothing). This value is written to `/proc/<pid>/oom_score_adj`. When memory
is low, the Linux kernel's OOM killer (or LMKD) kills the process with the
highest `oom_score_adj` first. The range is -1000 (never kill) to 1000 (kill
first), with app values typically ranging from 0 (foreground) to 999 (cached).

### Q: Can two activities from different apps be in the same task?

**A**: Yes. Suppose App A starts an activity in App B without `FLAG_ACTIVITY_NEW_TASK`.
If App B's activity has a matching `taskAffinity`, the new activity joins
App A's task. This is the default behavior for explicit intents. It is how
the share sheet, browser, and many other cross-app flows work.

### Q: What is the maximum number of activities in a task?

**A**: There is no strict maximum count, but `ActivityStarter` enforces a
"tree weight" limit of 300 (`MAX_TASK_WEIGHT_FOR_ADDING_ACTIVITY`). This
counts all activities and windows in the task. If exceeded, the entire task
is removed to prevent resource exhaustion.

### Q: How does the ActivityRecord relate to the WindowState?

**A**: `ActivityRecord` extends `WindowToken`, which extends
`WindowContainer<WindowState>`. This means an ActivityRecord IS a
WindowToken and directly contains WindowState children. When an activity
creates windows (its main window, dialogs, popups), those windows become
children of the ActivityRecord in the container tree. This gives the system
automatic cleanup: removing an ActivityRecord removes all its windows.

---

## 22.32 Android 17: Desktop Windowing in the WM Core

Desktop windowing -- freeform, movable, resizable app windows with captions, a
taskbar, and (increasingly) multiple desktops across external displays -- has
been maturing across releases. In Android 17 a large share of that work lands in
the WM core itself, not just in the Shell. This section covers the parts that
live in `frameworks/base/services/core/java/com/android/server/wm`.

### 22.32.1 The Desktop Mode Gate

Whether a device and a given launch can use desktop windowing is decided by
`DesktopModeHelper`:

```java
// frameworks/base/services/core/java/com/android/server/wm/DesktopModeHelper.java, line 100
public static boolean canEnterDesktopMode(@NonNull Context context) {
    return (isDeviceEligibleForDesktopMode(context)
            && DesktopModeFlags.ENABLE_DESKTOP_WINDOWING_MODE.isTrue())
            || isDesktopModeEnabledByDevOption(context);
}
```

Device eligibility combines several config resources and developer options:

| Helper method | What it checks |
|---------------|----------------|
| `isDesktopModeSupported()` | `R.bool.config_isDesktopModeSupported` |
| `canInternalDisplayHostDesktops()` | `R.bool.config_canInternalDisplayHostDesktops` |
| `isDesktopModeSupportedOnInternalDisplay()` | restrictions off, or internal display can host |
| `isDeviceEligibleForDesktopMode()` | supported, or enabled via dev option |
| `shouldEnforceDeviceRestrictions()` | the `ENFORCE_DEVICE_RESTRICTIONS` constant, read from the system property `persist.wm.debug.desktop_mode_enforce_device_restrictions` (default `true`) |

The feature flags themselves are modeled as enums rather than raw booleans:

- `DesktopModeFlags` (`frameworks/base/core/java/android/window/DesktopModeFlags.java`)
  wraps trunk-stable flags such as `ENABLE_DESKTOP_WINDOWING_MODE`, exposing an
  `isTrue()` accessor that also honors a developer-option override.
- `DesktopExperienceFlags`
  (`frameworks/base/core/java/android/window/DesktopExperienceFlags.java`)
  carries the broader "desktop experience" flags, including the
  multiple-desktops activation flags for desktop-first displays.

The Shell-side gate has also been refactored. The old static helper
`DesktopModeStatus`
(`frameworks/base/libs/WindowManager/Shell/shared/src/com/android/wm/shell/shared/desktopmode/DesktopModeStatus.java`)
is now `@Deprecated(forRemoval = true)`. It points callers at two newer shared
interfaces in the same package. `DesktopState` says which features are available
on the device and on a given display, such as `canEnterDesktopMode`.
`DesktopConfig` holds per-feature tuning, like the window-decoration view-host
pool size. Both are shared between WM Shell, SystemUI, and Launcher so the three
agree on what desktop windowing is enabled.

### 22.32.2 Where Desktop Windows Land: Launch Params

When an activity launches into a freeform/desktop context, its initial bounds
are computed server-side. The `LaunchParamsController` registers a dedicated
modifier for this, after the default one:

```java
// frameworks/base/services/core/java/com/android/server/wm/LaunchParamsController.java
void registerDefaultModifiers(ActivityTaskSupervisor supervisor) {
    final Context context = mService.mContext;
    registerModifier(new TaskLaunchParamsModifier(supervisor, context));
    registerModifier(new DesktopModeLaunchParamsModifier(context, supervisor,
            new DesktopModeCompatPolicy(context)));
}
```

`DesktopModeLaunchParamsModifier`
(`frameworks/base/services/core/java/com/android/server/wm/DesktopModeLaunchParamsModifier.java`)
extends `DefaultLaunchParamsModifier` and overrides `onCalculate()` to size and
position desktop windows. The actual geometry comes from
`DesktopModeBoundsCalculator`
(`frameworks/base/services/core/java/com/android/server/wm/DesktopModeBoundsCalculator.java`),
whose `calculateInitialBounds()` derives an "ideal" size from the stable display
bounds scaled by `DESKTOP_MODE_INITIAL_BOUNDS_SCALE`. It leaves
`DESKTOP_MODE_LANDSCAPE_APP_PADDING` for landscape apps.

#### Desktop Mode Launch Bounds Calculation

```mermaid
flowchart TD
    Start["startActivityInner() -> computeLaunchParams()"] --> LPC["LaunchParamsController.calculate()"]
    LPC --> M1["TaskLaunchParamsModifier<br/>(window layout prefs)"]
    M1 --> M2["DesktopModeLaunchParamsModifier.onCalculate()"]
    M2 --> Gate{"canEnterDesktopMode()<br/>and freeform context?"}
    Gate -->|No| Continue["RESULT_CONTINUE<br/>(use default bounds)"]
    Gate -->|Yes| Calc["DesktopModeBoundsCalculator<br/>.calculateInitialBounds()"]
    Calc --> Ideal["calculateIdealSize(stableBounds, scale)"]
    Ideal --> OutBounds["outParams.mBounds set"]
```

### 22.32.3 App Compatibility in Freeform

Because desktop windows can take arbitrary sizes, the app-compat machinery has
desktop-aware policies. `AppCompatConfiguration` caches the device's desktop
capability at construction:

```java
// frameworks/base/services/core/java/com/android/server/wm/AppCompatConfiguration.java, line 422
mCanEnterDesktopMode = DesktopModeHelper.canEnterDesktopMode(mContext);
```

`AppCompatUtils.isInDesktopMode()` treats a window as being in desktop mode when
its parent windowing mode is `WINDOWING_MODE_FREEFORM` and the device can enter
desktop mode. `DesktopAppCompatAspectRatioPolicy` constrains how letterboxed
or fixed-aspect-ratio apps are sized inside desktop windows. This keeps legacy
apps usable when dragged into a freeform window.

### 22.32.4 Connected Displays and Multiple Desktops

Android 17 invests heavily in *connected displays* (driving a desktop session on
an external monitor) and *multiple desktops* (more than one virtual desktop per
display). Much of this is flag-gated in `DesktopExperienceFlags`. The
server-side plumbing uses the existing multi-display hierarchy from Section
22.26: each external display is another `DisplayContent` under
`RootWindowContainer`, with its own `TaskDisplayArea`. The same launch-params
pipeline positions activities into the task area of the correct display.
Cross-display moves are coordinated through the transition system (Section 22.22).

The practical effect for the WM core is that the "which display, which desktop,
what bounds" decision is now a first-class part of activity launch. It is no
longer an afterthought that the Shell handles entirely.

A display can also default to *desktop-first* rather than phone-first. The Shell
side of that decision lives in `DesktopDisplayModeController`
(`frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/desktopmode/desktopfirst/DesktopDisplayModeController.kt`).
It sets a display's root windowing mode to freeform, so apps launch into a
desktop session by default. `DesktopFirstListenerManager` tracks the
listeners interested in that mode.

The behavior is gated by the
`enable_desktop_first_*` flag family and, for multi-desk activation on such
displays, `enable_multiple_desktops_default_activation_in_desktop_first_displays`.
Per-display desktop layout survives across sessions through
`DesktopPersistentRepository`
(`frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/desktopmode/data/persistence/DesktopPersistentRepository.kt`).
It serializes the in-memory `DesktopRepository` state to a DataStore-backed
protobuf. This lets a monitor that reconnects get its desks and window
bounds back.

### 22.32.5 SDK 37: No Orientation or Resizability Opt-Out on Large Screens

Large-screen devices already ignore an app's orientation request by default.
A `DisplayContent` whose smallest width is at least
`WindowManager.LARGE_SCREEN_SMALLEST_SCREEN_WIDTH_DP` (600dp) returns `true`
from `getIgnoreOrientationRequest()` unless that behavior was turned off:

```java
// frameworks/base/services/core/java/com/android/server/wm/DisplayContent.java, line 7419
boolean getIgnoreOrientationRequest() {
    if (mHasSetIgnoreOrientationRequest) {
        return super.getIgnoreOrientationRequest();
    }
    // Large screen (sw >= 600dp) ignores orientation request by default.
    return isLargeScreen() && !mWmService.isIgnoreOrientationRequestDisabled();
}
```

When the display ignores orientation requests, the app sets values through
`screenOrientation` in the manifest and `setRequestedOrientation()` at runtime.
These values do not change the window's orientation. Until Android 17, apps
could still opt out of the matching *resizability* restriction. They used the
package property `android.window.PROPERTY_COMPAT_ALLOW_RESTRICTED_RESIZABILITY`
for this. The property let a non-resizable activity (`resizeableActivity="false"`,
or a fixed `minAspectRatio`/`maxAspectRatio`) keep its compatibility sizing. The
activity was then not treated as universally resizable.

For apps targeting SDK 37 (`Build.VERSION_CODES.CINNAMON_BUN`), that opt-out is
disabled. `AppCompatResizeOverrides` carries the compat change:

```java
// frameworks/base/services/core/java/com/android/server/wm/AppCompatResizeOverrides.java, line 54
@ChangeId
@EnabledAfter(targetSdkVersion = Build.VERSION_CODES.BAKLAVA)
static final long DISABLE_OPT_OUT_UNIVERSAL_RESIZABLE_BY_DEFAULT = 447301631L;
```

`@EnabledAfter(BAKLAVA)` (SDK 36) means the change activates for apps targeting
SDK 37 and above. When it is enabled, `allowRestrictedResizability()` returns
`false` before it ever reads the package property, so
`PROPERTY_COMPAT_ALLOW_RESTRICTED_RESIZABILITY` has no effect. The activity is
treated as universally resizable on large screens. Its `resizeableActivity`,
`minAspectRatio`, and `maxAspectRatio` declarations stop constraining the window
the way they did on older target SDKs. The existing
`getIgnoreOrientationRequest()` default above also applies. So an SDK-37 app on
a >600dp display no longer controls its orientation or its resizability through
the manifest and runtime knobs it used before.

This is the WM-core side of the form-factor work covered in Chapter 62. The
aspect-ratio and letterboxing policies decide how a window is finally sized.
They live in the sibling `AppCompat*` classes (`AppCompatAspectRatioPolicy`,
`AppCompatAspectRatioOverrides`, `AppCompatOrientationPolicy`) in the same `wm`
package.

### 22.32.6 RRO-Tunable App-Compat Knobs: Camera Compat and Self-Kill Recovery

Some app-compat behavior is left for an OEM to tune per device through an
overlay or runtime resource overlay (RRO) rather than a compile-time decision.
`AppCompatConfiguration` reads several boolean resources from
`frameworks/base/core/res/res/values/config.xml` at construction, so an overlay
that redefines those booleans changes the behavior without touching framework
code. Three of them control treatments that matter on large screens and
foldables.

The first two govern the *simulate requested orientation* camera-compat
treatment. Suppose a fixed-orientation activity opens the camera on a display that
ignores orientation requests. Then the camera sensor buffer and the app window
can disagree about which way is up. The result is a sideways or stretched
viewfinder. `AppCompatCameraSimReqOrientationPolicy` letterboxes the activity to
its expected orientation. It also adjusts the camera and display rotation
signals to match what the app would see on a portrait phone.

Two resources gate it:

```xml
<!-- frameworks/base/core/res/res/values/config.xml, line 6982, 7000 -->
<bool name="config_isCameraCompatSimulateRequestedOrientationTreatmentEnabled">true</bool>
<bool name="config_isCameraCompatSimReqOrientationLandscapeTreatmentEnabled">false</bool>
```

`AppCompatConfiguration` reads both at lines 404-411 into
`mIsCameraCompatSimReqOrientationTreatmentEnabled` and
`mIsCameraCompatLandscapeTreatmentEnabled`. The first is the master switch for
the treatment, queried through `isCameraCompatSimReqOrientationTreatmentEnabled()`
and folded into `isAnyCameraCompatTreatmentEnabled()`. The second extends the
treatment to landscape cameras (apps that hardcode a portrait sensor). Per the
`isCameraCompatLandscapeTreatmentEnabled()` doc comment, it only takes effect
when the first resource is also true, because the same policy applies both. An
OEM whose camera HAL already returns correctly oriented buffers can turn the
treatment off in an overlay. A device with landscape sensors can opt into the
landscape variant.

The third resource controls *self-kill recovery* during display moves.
`AppCompatDisplayCompatPolicy` detects apps that finish themselves when they
receive a configuration change while moving between displays. It relaunches
them on the new display to keep the session alive. A move between two internal
displays (the fold/unfold transition on a foldable) is normally exempt. This is because the two
physical panels usually share most of their configuration. When the two
panels differ enough (for example in density) that the exemption causes
problems, an OEM can remove it:

```xml
<!-- frameworks/base/core/res/res/values/config.xml, line 3648 -->
<bool name="config_enableSelfKillRecoveryBetweenInternalDisplays">false</bool>
```

`onMovedToDisplay()` short-circuits when both the previous and new display are
`TYPE_INTERNAL`. The exception is when
`AppCompatConfiguration.isSelfKillRecoveryBetweenInternalDisplaysEnabled()`
(backed by this resource) returns true. Then the fold transition runs
through the same `SelfKillStateMachine` as a move to an external monitor. The
same policy class also names a Computer Control compat mode for moves to or from
a virtual Computer Control display. This mode is in addition to the
display-compat mode used for games.

---

## 22.33 Android 17 QPR2: AMS MemoryLimiter, Tracing, Self-Broadcasts, and WM Updates

Android 17 QPR2 (`android17-qpr2-release`, SDK `37.2` / `CINNAMON_BUN_2`) expands process
memory enforcement, Perfetto state tracing, broadcast routing, and WindowManager Shell behavior.

### 22.33.1 `MemoryLimiter` Expansion and Manifest Memory Budgets

`MemoryLimiter` (`frameworks/base/services/core/java/com/android/server/am/MemoryLimiter.java`,
line 114) enforces Linux cgroup v2 `memory.high` and `memory.swap.max` limits on app targets.
`ActivityManagerService` creates it at lines 2749 and 2835 and invokes `onSystemReady()`
at line 10200. Each `ProcessRecord` binds a `MemoryLimiter.Limiter` at lines 686, 790,
and 1732 to report PID and process-state changes.

#### `MemoryLimiter` Control and Breach Detection Flow

```mermaid
flowchart TD
    AMS["AMS + ProcessRecord<br/>(procstate and PID updates)"] --> Ctrl["ControllerEnabled<br/>(MemoryLimiter.java)"]
    UID["LimiterUidObserver<br/>(UID_OBSERVER_PROCSTATE / GONE)"] --> Ctrl
    WM["WindowMetricsListener<br/>(DisplayInfo bounds and density)"] --> Ctrl
    Manifest["ManifestMemoryBudgets<br/>(app and process budgets)"] --> Ctrl

    Ctrl -->|"write cgroup limits"| JNI["com_android_server_am_MemoryLimiter.cpp<br/>(memory.high and memory.swap.max)"]
    Events["memory.events.local"] -->|"inotify + epoll"| JNI
    JNI -->|"onLimitExceeded()"| Atom["ControllerEnabled.onLimitExceeded()<br/>FrameworkStatsLog:<br/>MEMORY_LIMITER_OVER_LIMIT_EVENT"]
    Atom --> Breach{"LIMIT_TYPE_ANON_SWAP?"}

    Breach -->|"No"| Done["Return (logged only)"]
    Breach -->|"Yes"| Prof["ProfilingServiceHelper<br/>+ delayed kill (30s)"]
    Prof --> Exit["ApplicationExitInfo<br/>REASON_MEMORY_LIMITER"]
```

QPR2 adds several subsystems to `MemoryLimiter`:

- **UID-level limits**: Behind `com.android.server.am.Flags.memoryLimiterUid()` (enabled in
    `cp4a`), `LimiterUidObserver` (`MemoryLimiter.java`, lines 1281-1403) monitors UID
    state transitions. It manages UID-level `LimiterEnabled` instances alongside per-process
    limit stacks (`memory_limiter_limit_stack`, enabled in `cp4a`). On a UID-group
    `LIMIT_TYPE_ANON_SWAP` breach (`pid == 0`), `onLimitExceeded()` (lines 1816-1824)
    schedules delayed kills across every PID in that UID.

- **`memory.events.local` monitoring**: In
    `frameworks/base/services/core/jni/com_android_server_am_MemoryLimiter.cpp`, `mMemWatcher`
    (line 649) uses `inotify` and `epoll` on `memory.events.local`
    (`CgroupFile::kMemoryEvent`, line 682). It watches only `MonitoredLimit::kMemoryHigh`
    (`readMemoryEvents().high`, line 483). `MonitoredLimit::kSwapMax` is not watched:
    `getEventCount()` returns `0` (line 485), and `unwatch()` (lines 415-416) and
    `setExceeded()` (lines 585-586) are no-ops. Once `memory.high` triggers, `Monitor::run()`
    (lines 1052-1166) switches to 30-second `epoll_wait` timeouts (`RED_POLL_PERIOD_MS`,
    line 68). Those timeouts poll `testAnonSwap()` (`anon + shmem + memory.swap.current`) to
    detect `LIMIT_TYPE_ANON_SWAP` breaches.

- **`pmgd` exemption**: `ControllerEnabled.initializeExemptList()` (`MemoryLimiter.java`,
    lines 1548-1567) populates `mExemptList` with
    `config_defaultOnDeviceSandboxedInferenceService` and `mInjector.readPmgdProcesses()`.
    Separately, `LimiterEnabled.baselineLimits()` (line 2060) skips system UIDs
    (`mUid < FIRST_APPLICATION_UID`) using `mSystemAppLimits = ProcessLimits.sIgnored` (line
    1543).

- **`ManifestMemoryBudgets` and `WindowMetrics` scaling**: `ManifestMemoryBudgets`
    (`frameworks/base/services/core/java/com/android/server/am/ManifestMemoryBudgets.java`,
    line 40) reads package and process `MemoryBudgetInfo` declarations. It filters entries by
    active device feature (`FEATURE_AUTOMOTIVE`, `FEATURE_LEANBACK`, or `FEATURE_WATCH`).
    Behind `com.android.server.am.Flags.memoryLimiterSetsMemoryBudget()` (enabled in `cp4a`),
    `LimiterEnabled.manifestLimits()` (lines 2104-2149) caps manifest budgets at system
    ceilings. For display-scaled budgets, `WindowMetricsListener` (lines 959-1071 and
    1222-1255) reads `DisplayInfo` from `DisplayManager` and recalculates limits on display
    changes.

- **`PackageManager.getMemoryBudgets()`**: `ApplicationInfo.memoryBudgets`
    (`ApplicationInfo.java`, lines 121-122) is `@Hide` and is populated only when
    `GET_MEMORY_BUDGETS` is requested. Behind `android.app.Flags.memoryBudgetsEnabled()`
    (enabled in `cp4a`), `PackageManager.getMemoryBudgets(ApplicationInfo)`
    (`frameworks/base/core/java/android/content/pm/PackageManager.java`, lines 6244-6245)
    provides the public `@FlaggedApi` accessor. `ApplicationPackageManager.getMemoryBudgets()`
    (`frameworks/base/core/java/android/app/ApplicationPackageManager.java`, lines 551-567)
    lazily calls `getApplicationInfoAsUser(..., GET_MEMORY_BUDGETS, userId)` and caches the
    result on `info.memoryBudgets`. `MemoryBudgetService` (`MemoryBudgetService.java`,
    line 34) is registered as `"memory_budget"` at `ActivityManagerService.java`, line 2268
    for runtime dynamic budgets.

- **`AppExitInfo` and `statsd` atoms**: Behind
    `android.app.Flags.memoryLimiterAppExitinfo()` (enabled in `cp4a`),
    `Injector.killProcess()` (`MemoryLimiter.java`, lines 888-896) tags kills with
    `ApplicationExitInfo.REASON_MEMORY_LIMITER` (`ApplicationExitInfo.java`, line 194) and
    `SUBREASON_KILL_UID` or `SUBREASON_KILL_PID`. Breach callbacks also emit
    `FrameworkStatsLog.MEMORY_LIMITER_OVER_LIMIT_EVENT` atoms (lines 1756-1779). A
    token-bucket throttle (`MemoryLimiter.java`, lines 1684-1718) caps bursts at
    `MAX_TOKENS = 8` and refills 1 token per 15-minute `TOKEN_PERIOD_MS`.

### 22.33.2 `ProcessStateDataSource` and Perfetto State Tracks

`ProcessStateDataSource`
(`frameworks/base/services/core/java/com/android/server/am/ProcessStateDataSource.java`,
line 49) registers the `"android.process_state"` Perfetto data source at
`ActivityManagerService.java`, line 10178. It writes end-of-trace process and freezer
baselines using `setWillNotifyOnStop(true)` and `setPostponeStop(true)` (lines 71-74).

When a Perfetto session stops, `Instance.onStop()` (lines 218-230) dispatches `emit()`
onto a `"ProcessStateDS"` `HandlerThread` and calls `stopDone()` afterward. Inside `emit()`
(lines 83-110), `ProcessStateDataSource` snapshots `mAms.mProcessList.getLruProcessesLOSP()`
under `mProcLock` before releasing the lock and invoking `trace()`. Releasing `mProcLock`
first avoids lock-inversion deadlocks with Perfetto's `DataSource` locks. Each trace packet
packs two snapshot messages:

- `AndroidProcessStateSnapshot` (lines 114-143) -- Captures PID, UID, `proc_state`,
    `oom_score`, `capability_flags`, `process_name`, `start_seq_id`, `start_time_ms`, and
    the kernel `process_group` mapped via `OomAdjuster.schedGroupToThreadGroup()`.

- `AndroidFreezerStateSnapshot` (lines 151-183) -- Captures UID, PID, and either
    `frozen_dur_ms` or `unfrozen_dur_ms` plus `unfreeze_reason` for processes with active
    freeze history.

For continuous events, `PerfettoCategories`
(`frameworks/base/core/java/android/os/PerfettoCategories.java`, lines 57-83) defines
four named process tracks. `ActivityManagerService` and `AppExitInfoTracker` (line 1096)
emit `"proc_lifecycle"` events. `OomAdjuster` (line 2511) and `Process` (lines 1416 and 1437)
emit `"proc_state"` events. `BroadcastQueueImpl` (lines 2505 and 2988) emits `"broadcast"`
events, and `CachedAppOptimizer` (lines 2981 and 3047) emits `"freezer"` events.

### 22.33.3 `OomAdjuster` `ProcStatsUpdater` Offloading

`OomAdjuster` now delegates process-statistics and association-state accounting through the
`ProcStatsUpdater` interface
(`frameworks/base/services/core/java/com/android/server/am/psc/ProcStatsUpdater.java`,
line 31). `ActivityManagerService` constructs `ProcStatsUpdaterImpl`
(`frameworks/base/services/core/java/com/android/server/am/ProcStatsUpdaterImpl.java`,
line 41) and passes it to `ProcessStateController.Builder` at line 2800.

When `com.android.server.am.Flags.offloadAssociationStateTracking()` is enabled,
`ProcStatsUpdaterImpl` creates a background `ServiceThread` named `"OomAdjuster:procstats"`
at `Process.THREAD_PRIORITY_BACKGROUND` (lines 64-67). `OomAdjusterImpl` calls
`mProcStatsUpdater.trackProcState()` (lines 2191, 2335, and 2535), and AMS calls
`mProcStatsUpdater.completeUpdate()` at line 21514. Those calls post
`MSG_TRACK_PROC_STATE` and `MSG_OOM_ADJ_UPDATED` to the worker thread, removing
`ProcessStatsService.mLock` contention from the OOM-adjustment path. The flag defaults to disabled in `flags.aconfig` (lines 472-480). It is not turned on in
`cp4a`, so calls run synchronously unless overridden.

### 22.33.4 Self-Broadcast Redirection in `BroadcastQueue`

Behind `com.android.server.am.Flags.downgradeSelfBroadcasts()` (enabled in `cp4a`),
`BroadcastQueueImpl.enqueueBroadcastLocked()`
(`frameworks/base/services/core/java/com/android/server/am/BroadcastQueueImpl.java`,
lines 853-858) checks `r.isSelfBroadcast(skipReasons)`. `BroadcastRecord.isSelfBroadcast()` (`BroadcastRecord.java`, lines 703-750) returns `true`
when `callingUid` equals `realCallingUid` and any explicit target matches `callerPackage`. Every
non-skipped receiver must also run in the same process as `callerApp`. `BroadcastController`
(lines 624-632) applies the same process-match rule to tag self-sent sticky broadcasts.

When `isSelfBroadcast()` returns `true`, `redirectSelfBroadcastLocked()`
(`BroadcastQueueImpl.java`, lines 2817-2853) skips server-side `BroadcastProcessQueue`
scheduling. Instead, it calls `IApplicationThread.scheduleSelfBroadcast(data)` oneway on
the sender's process, logs `SELF_BROADCAST_REDIRECTED` and a `"broadcast"` Perfetto event
(lines 2983-3003), and appends the record to `BroadcastHistory`. On the client side,
`ActivityThread` (line 1282) hands `SelfBroadcastData` to `SelfBroadcastQueue`
(`frameworks/base/core/java/android/app/SelfBroadcastQueue.java`, line 48).
`SelfBroadcastQueue` runs receivers sequentially on the main `Looper`. It delivers unordered
registered receivers fire-and-forget and pauses on tracked receivers via
`SelfBroadcastFinishController`. It also emits `"self_broadcast_execution"` trace slices.

### 22.33.5 `WindowManagerNativeService` and `FocusNotificationController`

Native and Rust system daemons (such as `hidservice`) need window focus updates without
pulling in the full `IWindowManager` interface. To support them, `WindowManagerService`
creates `FocusNotificationController` (`FocusNotificationController.java`, line 39) and
`WindowManagerNativeService` (`WindowManagerNativeService.java`, line 32) at lines
1581-1582. Behind `com.android.hardware.input.Flags.enableHidApiInputReports()`, WMS
publishes `"window_native"` (`IWindowManagerNative`) via `ServiceManager.addService()` at
lines 6176-6181. `WindowManagerNativeService` enforces `Manifest.permission.MONITOR_INPUT`
and forwards `IFocusListener` registration to `FocusNotificationController`, which
receives updates from `WindowManagerService.reportFocusChanged()` (line 6259),
`DisplayContent` (line 3993), and `RootWindowContainer` (line 506).

### 22.33.6 WM Shell Desktop, Letterbox, and PiP Updates

Several QPR2 updates in `frameworks/base/libs/WindowManager/Shell` and `services/core/java/com/android/server/wm`
refine desktop windowing, letterboxing, and Picture-in-Picture (PiP):

- **Desktop tiling preserved across rotation**: Behind
    `com.android.window.flags.Flags.enableWindowRepositioningOnRotation()` (off by default
    and not set in `cp4a`), `DesktopTasksController.onDisplayChange()`
    (`DesktopTasksController.kt`, lines 1429-1539) acts as a
    `DisplayChangeController.OnDisplayChangingListener`. On 90-degree or 270-degree
    rotations, `updateTasksOnDisplayLayoutChange()` updates freeform task bounds in the
    rotation `WindowContainerTransaction` and preserves `LEFT` and `RIGHT` tiled tasks per
    desk. `DesktopTilingDecorViewModel` (lines 100-102) yields display-change handling to
    `DesktopTasksController` when that flag is active.

- **Desktop task minimize, close, and status bar input layer**: `DesktopTasksController`
    implements `minimizeTask()` (lines 2586-2687) and `closeTask()` (lines 2804-2913).
    `DesktopModeKeyGestureHandler` (lines 256-272) wires both operations to keyboard
    shortcuts. `minimizeTask()` untiles tasks unless `Flags.restoreTilingOnUnminimize()` is
    true, routes auto-enter-PiP tasks through `TRANSIT_PIP`, exits immersive mode, and calls
    `DesksOrganizer.minimizeTask()`. Behind `com.android.window.flags.notify_recents_minimize`
    (enabled in `trunk_staging`, off in `cp4a`), `DesktopMixedTransitionHandler` and
    `RecentTasksController` also report minimize events to Recents. Separately,
    `AppHandleViewHolder` (`AppHandleViewHolder.kt`, lines 120-122) skips adding the
    status bar input layer when `R.bool.config_removeStatusBarInputLayer` or
    `Flags.removeStatusBarInputLayerOnDesktop()` is enabled.

- **Letterbox cleanup on task removal**: Behind
    `com.android.window.flags.Flags.cleanupLetterboxRepositoryOnTaskRemoval()` (enabled in
    `cp4a`), `LetterboxTaskListenerAdapter` (`LetterboxTaskListenerAdapter.kt`, lines 52-80)
    registers a `TaskStackListenerCallback`. It deletes `LetterboxTaskInfoRepository` entries
    on both `onTaskRemoved()` and `onTaskVanished()`. When
    `Flags.appCompatRefactoringUseActivityLeashForLetterboxing()` is enabled,
    `MultiSurfaceLetterboxController.destroyLetterboxSurface()`
    (`MultiSurfaceLetterboxController.kt`, lines 76-97) and its sibling controllers treat
    `key.activityToken == null` as a task-wide teardown and remove every surface matching
    `key.taskId`.

- **PiP CTA overlay menu and keyboard focus**: Behind `android.app.Flags.enablePipOverlayActions()`
    (enabled in `cp4a`), `PipOverlayMenuView` (`PipOverlayMenuView.java`, lines 61-479)
    renders primary and secondary call-to-action overlay controls. Those controls sit on top of
    standard or UMO PiP menus and switch the primary button between icon and pill modes at
    `284dp`. Behind `android.view.flags.Flags.enableGlobalKeyboardWindowNavigation()`,
    `PhonePipMenuController` (`PhonePipMenuController.java`, lines 892 and 909) registers
    `WindowManager.SYSTEM_ACTION_PIP`. This lets `FocusCycler`
    (`frameworks/base/services/core/java/com/android/server/wm/FocusCycler.java`, lines 263-283)
    open and focus the windowless PiP menu during keyboard focus traversal.

### 22.33.7 Isolated-Process Accounting and `AppStartInfo` Tracking

Android 17 QPR2 updates cgroup attribution and startup telemetry for isolated and SDK sandbox
processes:

- **Parent-UID cgroup accounting for isolated processes**: Behind
    `com.android.server.am.isolated_process_accounting`
    (`frameworks/base/services/core/java/com/android/server/am/flags.aconfig:360-365`, `ENABLED`
    and `READ_ONLY` in `cp4a`), `ProcessRecord.getCgroupUid()`
    (`frameworks/base/services/core/java/com/android/server/am/ProcessRecord.java:746-754`) returns
    `info.uid` instead of the isolated UID when `info.uid >= Process.FIRST_APPLICATION_UID`.
    `ProcessList` (`ProcessList.java:2661, 2806`), `CachedAppOptimizer` (`CachedAppOptimizer.java:1726, 2565`),
    and `ActivityManagerService.setProcessGroup()` (`ActivityManagerService.java:21445`) all call
    `getCgroupUid()`. That routes isolated processes into the owner app's UID cgroup for memory
    accounting, freezing, and process-group kills.

- **`AppStartInfo` isolated-process and QPR2 tracking**: `android.app.app_start_info_isolated_process`
    (`frameworks/base/core/java/android/app/performance.aconfig:102-110`, `ENABLED` and `READ_ONLY`
    in `cp4a`) updates UID resolution. With this flag on, `AppStartInfoTracker.resolveUid()`
    (`AppStartInfoTracker.java:553-568`) maps isolated UIDs back to the parent app UID via
    `ProcessList.getAppUidForIsolatedUid()`. `addTimestampToStart()` (`lines 614-643`),
    `onProcessStarted()` (`lines 645-671`), and `addStartInfoLocked()` (`lines 674-704`) fold
    isolated starts into the parent app's container and record SDK sandbox starts under both UIDs.
    `checkCompletenessAndCallback()` (`lines 722-727`) skips parent completion callbacks for
    isolated or sandbox records. Separately, behind `android.app.app_start_info_26q4`
    (`performance.aconfig:87-92`, `ENABLED` and `READ_ONLY` in `cp4a`), `isAddTimestampAllowed()`
    (`AppStartInfoTracker.java:1452-1475`) rejects timestamps past the post-launch window or after
    `START_TIMESTAMP_FULLY_DRAWN`.

### 22.33.8 Activity Launch StrictMode, Trampoline Tracing, and BAL Reporting

Android 17 QPR2 adds server-to-app `StrictMode` callbacks for aborted background activity launches
and task trampolines, alongside detailed trampoline tracing:

- **`ActivityLaunchStrictModeController` and `StrictMode` callbacks**: When an app enables
    `DETECT_VM_BACKGROUND_ACTIVITY_LAUNCH_ABORTED` or `DETECT_VM_TASK_TRAMPOLINE` on `VmPolicy`,
    `StrictMode.registerActivityLaunchStrictModeCallback()` (`frameworks/base/core/java/android/os/StrictMode.java:2392-2427`)
    registers an `IActivityLaunchStrictModeCallback` singleton with
    `ActivityTaskManagerService.registerActivityLaunchStrictModeCallback()`
    (`ActivityTaskManagerService.java:6797-6813`). `ActivityLaunchStrictModeController`
    (`frameworks/base/services/core/java/com/android/server/wm/ActivityLaunchStrictModeController.java:40-125, 168-198`)
    tracks up to 10 callbacks per UID with `DeathRecipient` cleanup.
    `BackgroundActivityStartController.strictModeLaunchAborted()`
    (`BackgroundActivityStartController.java:1132-1138`) invokes
    `notifyBackgroundActivityLaunchViolation()` when BAL blocks a launch.
    `TaskTrampolineDetector.checkTaskTrampoline()` (`TaskTrampolineDetector.java:72-108`) invokes
    `notifyTaskTrampolineViolation()` at line 105 when `strict_mode_task_trampoline` returns true.
    On debuggable builds, `log_task_trampolines` (`ENABLED` and `READ_ONLY` in `cp3a`) also emits
    `TaskTrampoline` trace markers.

- **BAL abort return codes and trampoline tracing**: `com.android.window.flags.bal_report_aborted_activity_starts`
    (`frameworks/base/core/java/android/window/flags/responsible_apis.aconfig:31-35`, `ENABLED` and
    `READ_ONLY` in `cp4a`) changes the caller return value. When on,
    `ActivityStarter.getExternalResult()` (`ActivityStarter.java:1715-1721`) returns `START_ABORTED`
    to the caller instead of masking it as `START_SUCCESS`. For diagnostics, `ActivityMetricsLogger`
    gates per-sequence trampoline chain async traces (`#seq:cookie` on the WM trace track) behind
    `com.android.window.flags.trampoline_tracing` (`ActivityMetricsLogger.java:2366`,
    `windowing_frontend.aconfig:546-553`, `ENABLED` and `READ_ONLY` in `cp3a`).

### 22.33.9 Per-Display Task Restoration on User Switch (`TaskRestorationController`)

`TaskRestorationController`
(`frameworks/base/services/core/java/com/android/server/wm/TaskRestorationController.java:41-424`)
extracts user-switch task persistence from `RootWindowContainer.switchUser()`
(`RootWindowContainer.java:2079-2100`). Behind `com.android.window.flags.restore_task_state_per_display`
(`frameworks/base/core/java/android/window/flags/windowing_sdk.aconfig:161-169`, `ENABLED` and
`READ_ONLY` in `cp4a`), it replaces the home-display-only `mUserVisibleRootTasks` list with
`mUserVisibleRootTasksPerDisplay`.

During `saveUserVisibleTasks()` (`lines 67-105`), `TaskRestorationController` walks every display
visible to the outgoing user and records visible root task IDs per display. It also keeps
communal always-visible tasks via `persistAlwaysVisibleUserTaskIfNeeded()` (`lines 107-130`). On switch-in, `restoreUserVisibleTasks()` (`lines 132-191`) brings saved root tasks back to front
on each display visible to the incoming user. If it restores no task, it calls
`resumeHomeActivity()`. For background users, `trackBgUserVisibleTaskIfNeeded()` (`lines 384-401`)
and `onTaskParentChanged()` (`lines 422-430`) maintain per-display top-task state dynamically.

---

## 22.34 Try It: Tracing and Debugging

This section provides hands-on exercises for observing the activity and
window management system in action.

### 22.34.1 Exercise 1: Inspect Window Hierarchy with dumpsys

**Objective**: Examine the live window hierarchy to understand the container
tree.

**Step 1: Dump the window hierarchy**

```bash
# Full window dump
adb shell dumpsys window windows

# More concise -- just the hierarchy
adb shell dumpsys window containers
```

**Step 2: Understand the output**

The `dumpsys window containers` output shows the WindowContainer tree
indented by depth. Here is an annotated example:

```
ROOT type=undefined mode=fullscreen override-mode=undefined
  #0 Display 0 name="Built-in Screen"
    #2 Leaf:36:36 type=undefined
      #0 WindowToken{...} type=2024        <-- Navigation bar
    #1 DefaultTaskDisplayArea type=undefined
      #2 Task=1 type=home mode=fullscreen   <-- Home task
        #0 Task=7 type=home
          #0 ActivityRecord{... com.android.launcher3/.Launcher}
            #1 Window{... com.android.launcher3/...Launcher}
      #1 Task=42 type=standard             <-- App task
        #0 ActivityRecord{... com.android.settings/.Settings}
          #0 Window{... com.android.settings/.Settings}
      #0 Task=2 type=recents                <-- Recents
    #0 Leaf:0:1 type=undefined
      #0 WindowToken{...} type=2013        <-- Wallpaper
```

**Step 3: Dump activity stacks**

```bash
# Activity-focused dump
adb shell dumpsys activity activities
```

This shows:

- All display areas and their task stacks
- Each task with its activities
- Activity states (RESUMED, PAUSED, STOPPED, etc.)
- Activity flags and launch modes

**Step 4: Inspect a specific activity**

```bash
# Dump details for a specific package
adb shell dumpsys activity activities | grep -A 20 "com.android.settings"
```

### 22.34.2 Exercise 2: Monitor Activity Lifecycle Events

**Objective**: Watch lifecycle transitions in real-time.

```bash
# Monitor ActivityManager events
adb logcat -s ActivityManager:I ActivityTaskManager:I

# Or use the more detailed WM tags
adb logcat -s "WindowManager:V" "ActivityTaskManager:V"
```

Launch an activity and observe the log output:

```
I ActivityTaskManager: START u0 {cmp=com.android.settings/.Settings} from uid 2000
I ActivityTaskManager: Displayed com.android.settings/.Settings: +412ms
```

### 22.34.3 Exercise 3: Inspect Process Priorities

**Objective**: Observe OOM adj values for running processes.

```bash
# View all processes and their OOM adj
adb shell dumpsys activity oom

# Or get the raw values from procfs
adb shell cat /proc/<pid>/oom_score_adj
```

The `dumpsys activity oom` output groups processes by their OOM adj bucket:

```
  FOREGROUND (0):
    proc #0: fore  T/A/T  trm: 0 12345:com.android.launcher3/u0a54 (top-activity)

  VISIBLE (100):
    proc #1: vis   A/S/-  trm: 0 12346:com.android.systemui/u0a38 (vis-activity)

  PERCEPTIBLE (200):
    proc #2: prcp  S/-/-  trm: 0 12347:com.android.music/u0a67 (fg-service)

  CACHED (900+):
    proc #5: cch+5 B/-/-  trm: 0 12350:com.example.app/u0a94 (cch-activity)
```

### 22.34.4 Exercise 4: Force a Configuration Change

**Objective**: Observe how the framework handles configuration changes.

```bash
# Rotate the screen
adb shell settings put system accelerometer_rotation 0
adb shell settings put system user_rotation 1  # landscape

# Watch the logs
adb logcat -s ActivityManager:I | grep -i config
```

You will see:

1. Configuration change detected
2. Activities being destroyed and recreated (unless they handle the change)
3. Window layout recalculation

### 22.34.5 Exercise 5: Examine Task State with am Commands

```bash
# List all tasks
adb shell am stack list

# Get task details
adb shell dumpsys activity recents

# Start an activity in a specific task
adb shell am start --task <taskId> -n com.android.settings/.Settings

# Move a task to front
adb shell am task focus <taskId>

# Remove a task
adb shell am stack remove <taskId>
```

### 22.34.6 Exercise 6: Window Inspector with wm Commands

```bash
# Get display info
adb shell wm size
adb shell wm density

# Override display size (useful for testing)
adb shell wm size 1080x1920
adb shell wm density 480

# Reset overrides
adb shell wm size reset
adb shell wm density reset

# Get surface flinger state
adb shell dumpsys SurfaceFlinger --list
```

### 22.34.7 Debugging Tips for Framework Developers

1. **Enable verbose WM logging**:
   ```bash
   adb shell wm logging enable-text WM_DEBUG_ADD_REMOVE
   adb shell wm logging enable-text WM_DEBUG_FOCUS
   adb shell wm logging enable-text WM_DEBUG_STARTING_WINDOW
   ```

2. **Capture a bug report with all state**:
   ```bash
   adb bugreport > bugreport.zip
   ```
   The bug report contains complete `dumpsys` output for all relevant
   services.

3. **Use `am monitor` for lifecycle events**:
   ```bash
   adb shell am monitor
   ```
   This opens an interactive monitor that shows activity lifecycle events
   and allows blocking activities (useful for testing ANR handling).

4. **Trace specific Binder calls**:
   ```bash
   adb shell atrace -t 5 am wm view > trace.txt
   ```

5. **Examine the surface hierarchy**:
   ```bash
   adb shell dumpsys SurfaceFlinger
   ```
   This shows all surface layers, their Z-order, and buffer state.

### 22.34.8 Exercise 7: Inspect Desktop Windowing and OOM State

**Objective**: Observe the Android 17 desktop-windowing and process-state
machinery.

```bash
# Is desktop windowing available on this build?
adb shell dumpsys window | grep -i desktop

# List tasks and their windowing modes (look for freeform mode)
adb shell dumpsys activity activities | grep -E "mode=|windowingMode"

# Force a task into freeform (on a device that supports desktop mode)
adb shell am stack list
adb shell wm get-multi-window-config   # inspect current multi-window config

# Process priorities now reported via the Process State Controller
adb shell dumpsys activity oom

# Check connected/external displays
adb shell dumpsys display | grep -E "Display id|mType|flags"

# Inspect MemoryLimiter status and limits
adb shell am memory-limiter status
```

The `dumpsys activity oom` output still prints the OOM adj buckets
(`FOREGROUND`, `VISIBLE`, `PERCEPTIBLE`, `CACHED`, ...). But in Android 17,
`OomAdjusterImpl` computes those values inside the
`com.android.server.am.psc` package. The constants come from
`psc/Constants.java`.

---

## Summary

In this chapter we explored the three pillars of Android's activity and
window management:

1. **AMS and ATMS Architecture**: The historical split between
   process management (AMS in `com.android.server.am`) and
   activity/task management (ATMS in `com.android.server.wm`).
   AMS uses its own `ActivityManagerGlobalLock` plus `mProcLock`, while ATMS
   shares the `WindowManagerGlobalLock` with WMS. This shared lock eliminates
   deadlocks between activity and window operations while ensuring atomicity
   of coupled state changes.

2. **Activity Lifecycle**: The `ActivityRecord.State` enum
   with 11 states from `INITIALIZING` through `DESTROYED` plus
   `RESTARTING_PROCESS`. The `ClientLifecycleManager` drives state transitions
   in client processes via `ClientTransaction` objects. Framework-side
   timeouts protect against hung applications: 500ms pause, 11s stop,
   10s destroy, 10s idle.

3. **The Container Hierarchy**: The unified tree builds on `WindowContainer`
   (line 124). It extends from `RootWindowContainer` through
   `DisplayContent` (inherits from `RootDisplayArea`), `DisplayArea`,
   `TaskDisplayArea`, `Task` (extends `TaskFragment`), `TaskFragment`
   (extends `WindowContainer`), and `ActivityRecord` (extends `WindowToken`),
   down to `WindowState`. This elegant design means activities ARE window
   tokens, and removing a container automatically removes all descendants.

4. **Window Addition Flow**: The path from
   `WindowManager.addView()` through `ViewRootImpl.setView()`,
   `Session.addToDisplay()` (Binder IPC), to `WMS.addWindow()` (line 1717).
   That method does extensive validation (token checks for each window
   type, permission verification, display access control, duplicate
   detection). It also does setup (`WindowState` creation, `InputChannel`
   pair, surface allocation, policy configuration). In Android 17 the IME-window attachment path
   resolves an `ImeWindowToken` to survive work-profile switches.

5. **WMS Architecture**: The service has `mWindowMap` (global window
   registry) and `mSessions` (per-process connections). It also has a
   display-thread model, five focus update modes, and the
   `WindowSurfacePlacer` layout engine. The `PriorityDumper` collects
   diagnostic data at critical/high/normal priorities.

6. **Intent Resolution and Launch Pipeline**: The flow starts at
   `ATMS.startActivityAsUser()` (line 1316). It continues through the
   `ActivityStarter` pipeline. First comes `execute()` (line 872, metrics +
   HeavyWeight check). Then comes `executeRequest()` (line 1132, validation +
   permissions + interceptors + BAL check + ActivityRecord creation). Last
   comes `startActivityInner()` (line 2062, `computeLaunchingTaskFlags()` +
   `computeTargetTask()` + task reuse/creation + resume). Five launch modes, the 300-weight task limit, the interceptor
   chain, and the move-to-front decision logic.

7. **Process Management (psc refactor)**: In Android 17 the OOM-adjustment
   machinery moved to the new `com.android.server.am.psc` package. The OOM adj
   ladder from `SYSTEM_ADJ` (-900) through `FOREGROUND_APP_ADJ` (0) to
   `CACHED_APP_MAX_ADJ` (999), and the six scheduling groups, now live in
   `psc/Constants.java`. AMS builds a `ProcessStateController` and obtains the
   `OomAdjuster` (now abstract, with `OomAdjusterImpl` implementing a
   graph-based importance model) from it. Process start via
   `ProcessList.startProcess()` (line 2498) forks from Zygote (regular, app, or
   WebView). Communication with LMKD via 12 binary protocol commands over a
   local socket. The `CachedAppOptimizer` freezer for cached process power
   savings.

8. **Advanced Topics**: The `setState()` side effects
   and battery/usage stats integration. The recursive `resumeTopActivity`
   pipeline and pause-before-resume protocol. The `recycleTask()` mechanism
   and intent flag processing. Multi-window/TaskFragment architecture.

    The starting window (splash screen) system. The `WindowSurfacePlacer` layout
    loop. Configuration change propagation. ANR detection timeouts. Lock task
    mode enforcement. The recent tasks persistence system.

    Visibility computation uses `ensureActivitiesVisible()`, now refactored
    into the `WindowContainerVisibilityHelper`. Shell transitions (Android 13+)
    have their own animation controllers. The input dispatch connection uses
    `InputChannel` socket pairs. Design patterns also recur
    throughout the system: container trees, object pools, two-phase
    commits, deferred execution, and unforgeable Binder tokens.

9. **Desktop Windowing (Android 17)**: The maturing desktop-windowing path.
   `DesktopModeFlags`/`DesktopExperienceFlags` and
   `DesktopModeHelper.canEnterDesktopMode()` gate it. Server-side launch
   positioning uses the `DesktopModeLaunchParamsModifier` and
   `DesktopModeBoundsCalculator`. The
   connected-displays and multiple-desktops work is tracked through dedicated flag enums.

10. **Android 17 QPR2 Updates**: `MemoryLimiter` adds UID-level limits,
    `memory.events.local` watches, `pmgd` exemptions, `ManifestMemoryBudgets` with
    `WindowMetrics` recalculation, and `REASON_MEMORY_LIMITER` exit records.
    `ProcessStateDataSource` writes `"android.process_state"` trace-stop dumps
    alongside named process tracks, while `ProcStatsUpdaterImpl` adds an
    optional `OomAdjuster:procstats` offload thread. `BroadcastQueueImpl` redirects
    same-process broadcasts to client-side `SelfBroadcastQueue`. On the WM side,
    `WindowManagerNativeService` serves native focus listeners. Shell adds desktop rotation
    tiling, task minimize/close refinements, letterbox cleanup, and the PiP CTA overlay menu.

The next chapter will take a deep dive into the window system mechanics. It
covers how frames are computed and how surfaces are managed. It also covers
how the new shell transitions system orchestrates smooth animations between
activities and tasks.
