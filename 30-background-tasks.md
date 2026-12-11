# Chapter 30: Background Task Scheduling

Background work is the eternal tension in mobile operating systems. Users want
their email synced, their photos backed up, their news feeds refreshed, and
their notifications delivered promptly. But every background operation drains
battery, consumes network bandwidth, and competes for CPU and memory with the
foreground application. A typical device has hundreds of apps installed. This
gives a tragedy of the commons: each app's background work is individually
reasonable but collectively devastating to battery life.

Android's answer has evolved over a decade of increasingly aggressive
restrictions. This chapter traces the entire background execution
infrastructure. It covers these topics:

- The execution limits introduced in Android 8.0
- The JobScheduler, which replaced ad hoc background work with a
  constraint-aware scheduler
- The AlarmManager, which handles time-based wakeups
- The WorkManager abstraction layer
- Foreground services and their evolving requirements
- Broadcast restrictions that limit implicit wakeups

---

## 30.1 Background Execution Limits

Android 8.0 (Oreo, API 26) introduced the most significant restrictions on
background execution in the platform's history. Prior to Oreo, any application
could start services, register broadcast receivers, and perform work in the
background with minimal restrictions. The result was poor battery life and
degraded system performance.

### 30.1.1 The Pre-Oreo Problem

Before Android 8.0, background abuse was rampant:

- Apps started long-running services that persisted indefinitely
- Dozens of apps registered for the same implicit broadcasts (e.g.,
  `CONNECTIVITY_CHANGED`), causing broadcast storms that woke every registered
  app
- Background services consumed CPU, memory, and network with no coordination
- Users had no visibility into which apps were consuming resources in the
  background

### 30.1.2 Background Service Limitations

Starting with Android 8.0, apps targeting API 26+ are subject to:

1. **Background service restrictions**: An app in the background cannot freely
   call `startService()`. If the app is not in the foreground (no visible
   activities, no foreground service running), calling `startService()` throws
   an `IllegalStateException`.

2. **Allowed alternatives**:
   - `startForegroundService()` -- starts a service that must promptly call
     `startForeground()` and post a notification (the platform enforces a
     30 second default timeout; see §30.5.7)
   - `JobScheduler.schedule()` -- schedules constraint-aware work
   - `WorkManager.enqueue()` -- schedules deferrable work (AndroidX)

#### Background execution decision flow

```mermaid
flowchart TD
    A["App wants to do<br/>background work"] --> B{"Is app in<br/>foreground?"}
    B -->|Yes| C["startService() OK"]
    B -->|No| D{"What kind<br/>of work?"}
    D -->|"Time-sensitive,<br/>user-visible"| E["startForegroundService()<br/>+ prompt startForeground()"]
    D -->|"Deferrable,<br/>constraint-dependent"| F["JobScheduler.schedule()"]
    D -->|"Deferrable,<br/>needs guarantees"| G["WorkManager.enqueue()"]
    D -->|"Exact time<br/>needed"| H["AlarmManager<br/>(with restrictions)"]
    D -->|"Event-driven"| I["BroadcastReceiver<br/>(limited implicit)"]

    style B fill:#fff3e0
    style E fill:#e8f5e9
    style F fill:#e8f5e9
    style G fill:#e8f5e9
```

### 30.1.3 Foreground State Definition

The system defines an app as "in the foreground" if any of the following are
true:

| Condition | Example |
|-----------|---------|
| Has a visible Activity | App is open and on screen |
| Has a foreground Service | Music player, navigation, file upload |
| Connected via a foreground app | ContentProvider being used by a foreground app |
| Is in a temporary allowlist | Just received a high-priority FCM message |

The precise foreground/background state is tracked by `ActivityManagerService`
and its `UidRecord` for each application UID.

### 30.1.4 App Standby Buckets

Android 9.0 (Pie, API 28) introduced **App Standby Buckets**. These tier
background restrictions further, based on how recently and how often the
user interacted with each app:

| Bucket | Criteria | Job Frequency | Alarm Frequency |
|--------|----------|--------------|-----------------|
| **Active** | Currently in use or very recently used | No restrictions | No restrictions |
| **Working Set** | Used regularly, not currently active | Up to 2 hours deferred | Up to 6 minutes deferred |
| **Frequent** | Used often but not daily | Up to 8 hours deferred | Up to 30 minutes deferred |
| **Rare** | Rarely used | Up to 24 hours deferred | Up to 2 hours deferred |
| **Restricted** | Minimal user interaction, high battery use | Up to 24 hours, 1 job/day | Up to 24 hours deferred |

The bucket assignments are managed by `UsageStatsManagerInternal` and
`AppStandbyInternal`:

```java
// Bucket indices defined in JobSchedulerService
// frameworks/base/apex/jobscheduler/service/java/com/android/server/job/
//     JobSchedulerService.java
public static final int ACTIVE_INDEX = 0;
public static final int WORKING_INDEX = 1;
public static final int FREQUENT_INDEX = 2;
public static final int RARE_INDEX = 3;
public static final int NEVER_INDEX = 4;
public static final int RESTRICTED_INDEX = 5;
public static final int EXEMPTED_INDEX = 6;
```

### 30.1.5 Doze Mode and App Standby

Android 6.0 introduced **Doze mode**, which restricts background activity when
the device is stationary, unplugged, and the screen is off for an extended
period. Android 7.0 added a lighter "Doze on the go" that activates when the
screen is off (even if the device is moving).

#### Doze mode state transitions

```mermaid
stateDiagram-v2
    [*] --> Active: Screen on
    Active --> Idle: Screen off +<br/>stationary +<br/>unplugged
    Idle --> IdleMaintenance: Maintenance window
    IdleMaintenance --> Idle: Window ends
    Idle --> Active: Screen on /<br/>motion / charging

    state Idle {
        [*] --> LightDoze: Screen off
        LightDoze --> DeepDoze: Extended idle
    }

    note right of Idle
        In Doze:
        - No network access
        - No JobScheduler
        - No syncs
        - Alarms deferred
        - No wakelocks
    end note
```

During Doze, the system:

- Defers all alarms (except `setAlarmClock()` and allowlisted exact alarms)
- Blocks network access
- Suspends jobs and syncs
- Ignores wakelocks
- Periodically opens **maintenance windows** where deferred work can execute

### 30.1.6 Battery Saver

Battery Saver mode (user-activated or auto-triggered at low battery) adds
further restrictions:

- Reduces background network access
- Defers jobs and alarms
- Reduces location accuracy
- Limits background CPU usage
- Restricts visual effects (animations, live wallpapers)

### 30.1.7 Historical Evolution of Background Restrictions

| Android Version | API | Key Restriction |
|----------------|-----|-----------------|
| 6.0 (Marshmallow) | 23 | Doze mode, App Standby |
| 7.0 (Nougat) | 24 | Doze on the go, limited implicit broadcasts |
| 8.0 (Oreo) | 26 | Background service limits, broadcast limits |
| 9.0 (Pie) | 28 | App Standby Buckets |
| 10 (Q) | 29 | Background activity launch restrictions |
| 11 (R) | 30 | Foreground service type requirements |
| 12 (S) | 31 | Exact alarm restrictions, foreground service launch from background |
| 12L | 32 | Further foreground service restrictions |
| 13 (T) | 33 | Per-app language, refined runtime permissions |
| 14 (U) | 34 | Foreground service types enforced, SCHEDULE_EXACT_ALARM restricted |
| 15 (V) | 35 | `dataSync` foreground service 6 hour timeout |
| 16 | 36 | `setImportantWhileForeground()` job flag ignored for all apps regardless of target SDK |
| 17 | 37 | New `getPendingJobReasons*()` diagnostics, abandoned-job detection, per-network connectivity batching, Perfetto job tracing, start-user-before-alarm |
| 17 QPR2 | 37.2 | `JobInfo.CATEGORY_APP_UPDATES` standby exemption for registered app stores, `DesktopIdlenessTracker`, `RebootScheduler` (flag-gated) |

---

## 30.2 JobScheduler

JobScheduler is Android's primary mechanism for scheduling deferrable
background work. It was introduced in Android 5.0 (API 21). It lets apps declare
*what* work needs to be done and *under what conditions*. Then the system decides
*when* to run it. This enables the system to batch work, defer it to optimal
times (e.g., when charging and on Wi-Fi), and enforce standby bucket quotas.

### 30.2.1 Architecture Overview

```mermaid
graph TD
    subgraph "Application Process"
        APP["App Code"] --> JS_CLIENT["JobScheduler<br/>(client proxy)"]
        JOB_SERVICE["JobService<br/>(app-defined)"]
    end

    subgraph "System Server (JobScheduler APEX)"
        JS_CLIENT -->|"Binder IPC<br/>schedule(JobInfo)"| JSS["JobSchedulerService"]
        JSS --> JOB_STORE["JobStore<br/>(persistence)"]
        JSS --> CONTROLLERS["StateControllers"]
        JSS --> CONCURRENCY["JobConcurrencyManager"]
        JSS --> PENDING["PendingJobQueue"]

        CONTROLLERS --> CONN["ConnectivityController"]
        CONTROLLERS --> TIME["TimeController"]
        CONTROLLERS --> IDLE["IdleController"]
        CONTROLLERS --> BATT["BatteryController"]
        CONTROLLERS --> STORAGE["StorageController"]
        CONTROLLERS --> QUOTA["QuotaController"]
        CONTROLLERS --> FLEX["FlexibilityController"]
        CONTROLLERS --> BG["BackgroundJobsController"]
        CONTROLLERS --> DI["DeviceIdleJobsController"]
        CONTROLLERS --> CONTENT["ContentObserverController"]
        CONTROLLERS --> COMPONENT["ComponentController"]
        CONTROLLERS --> PREFETCH["PrefetchController"]

        CONCURRENCY -->|"Bind to service"| JOB_SERVICE
    end

    style JSS fill:#e1f5fe
    style CONTROLLERS fill:#fff3e0
```

The key components all live in the JobScheduler APEX module:

**Source path**: `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/`

### 30.2.2 JobSchedulerService

`JobSchedulerService` is the central coordinator. It extends `SystemService`
and implements two listener interfaces:

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/job/
//     JobSchedulerService.java
public class JobSchedulerService extends com.android.server.SystemService
        implements StateChangedListener, JobCompletedListener {

    public static final String TAG = "JobScheduler";

    /** The default maximum number of jobs that we allow an app to schedule */
    private static final int DEFAULT_MAX_JOBS_PER_APP = 150;

    /** Master list of jobs. */
    final JobStore mJobs;

    /** List of controllers that will notify this service of updates to jobs. */
    final List<StateController> mControllers;

    /** Queue of pending jobs ready to execute. */
    private final PendingJobQueue mPendingJobQueue = new PendingJobQueue();

    /** Manages concurrent job execution slots. */
    final JobConcurrencyManager mConcurrencyManager;

    // ...
}
```

Key constants and limits:

- **DEFAULT_MAX_JOBS_PER_APP = 150**: Each app can have at most 150 scheduled
  jobs by default. The actual ceiling is passed into the constructor, so it is
  configurable rather than a hard `MAX_JOBS_PER_APP` constant.
- **NUM_COMPLETED_JOB_HISTORY = 20**: The system keeps track of the 20 most
  recently completed jobs for debugging

The constructor also wires in a `JobPerfettoTracer` (see §30.7) so that each
job's lifecycle can be emitted to a Perfetto trace:

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/job/
//     JobSchedulerService.java
this(context, DEFAULT_MAX_JOBS_PER_APP, null, JobPerfettoTracer.create());
```

### 30.2.3 JobInfo: Declaring Work and Constraints

Applications describe their jobs using `JobInfo.Builder`:

```java
JobInfo jobInfo = new JobInfo.Builder(JOB_ID,
        new ComponentName(context, MyJobService.class))
    // Constraints
    .setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED)
    .setRequiresCharging(true)
    .setRequiresDeviceIdle(true)
    .setRequiresBatteryNotLow(true)
    .setRequiresStorageNotLow(true)

    // Timing
    .setMinimumLatency(15 * 60 * 1000)     // Don't run for at least 15 min
    .setOverrideDeadline(60 * 60 * 1000)    // Must run within 1 hour
    .setPeriodic(24 * 60 * 60 * 1000)       // Repeat every 24 hours

    // Persistence
    .setPersisted(true)  // Survive reboots

    // Content triggers
    .addTriggerContentUri(
        new JobInfo.TriggerContentUri(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            JobInfo.TriggerContentUri.FLAG_NOTIFY_FOR_DESCENDANTS))

    // Backoff policy
    .setBackoffCriteria(30_000, JobInfo.BACKOFF_POLICY_EXPONENTIAL)

    // Expedited job (API 31+)
    .setExpedited(true)

    // Estimated network usage
    .setEstimatedNetworkBytes(
        5 * 1024 * 1024,   // 5 MB download
        1024 * 1024)        // 1 MB upload

    .build();

// Schedule the job
JobScheduler scheduler = context.getSystemService(JobScheduler.class);
int result = scheduler.schedule(jobInfo);
// result == JobScheduler.RESULT_SUCCESS or RESULT_FAILURE
```

### 30.2.4 Constraint Types

The constraint system is the core of JobScheduler's value. Each constraint is
managed by a dedicated `StateController`:

| Constraint | Controller | Source File |
|-----------|-----------|------------|
| Network type/connectivity | `ConnectivityController` | `controllers/ConnectivityController.java` |
| Timing (delay, deadline, periodic) | `TimeController` | `controllers/TimeController.java` |
| Device idle | `IdleController` | `controllers/IdleController.java` |
| Charging / battery not low | `BatteryController` | `controllers/BatteryController.java` |
| Storage not low | `StorageController` | `controllers/StorageController.java` |
| Content URI changes | `ContentObserverController` | `controllers/ContentObserverController.java` |
| Quota enforcement | `QuotaController` | `controllers/QuotaController.java` |
| Flexibility | `FlexibilityController` | `controllers/FlexibilityController.java` |
| Background restrictions | `BackgroundJobsController` | `controllers/BackgroundJobsController.java` |
| Doze mode | `DeviceIdleJobsController` | `controllers/DeviceIdleJobsController.java` |
| App component enabled | `ComponentController` | `controllers/ComponentController.java` |
| Prefetch timing | `PrefetchController` | `controllers/PrefetchController.java` |

All controller source files are at:

**Source path**: `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/`

Some controllers (`BatteryController`, `ConnectivityController`,
`IdleController`) extend `RestrictingController` rather than `StateController`
directly. `RestrictingController` adds two hooks --
`startTrackingRestrictedJobLocked()` and `stopTrackingRestrictedJobLocked()` --
so that those controllers can also track jobs whose owning app is in the
`RESTRICTED` standby bucket. There, the constraint must hold even more strictly.
The idle-detection plumbing for `IdleController` lives in the
`controllers/idle/` subpackage (`DeviceIdlenessTracker`, `CarIdlenessTracker`,
`DesktopIdlenessTracker`, and the `IdlenessTracker`/`IdlenessListener`
interfaces). It lets the same controller use a different definition of "idle"
on a handheld, automotive, or desktop device (see §30.8.1).

### 30.2.5 StateController Architecture

All controllers extend the abstract `StateController` base class:

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/job/
//     controllers/StateController.java
public abstract class StateController {
    protected final JobSchedulerService mService;
    protected final StateChangedListener mStateChangedListener;
    protected final Context mContext;
    protected final Object mLock;

    /**
     * Implement the logic here to decide whether a job should be
     * tracked by this controller.
     */
    public abstract void maybeStartTrackingJobLocked(
            JobStatus jobStatus, JobStatus lastJob);

    /**
     * Remove job from this controller's tracking.
     */
    public abstract void maybeStopTrackingJobLocked(
            JobStatus jobStatus, JobStatus lastJob);

    /**
     * Called when a controller's state changes to evaluate
     * which jobs are now ready.
     */
    public void evaluateStateLocked(JobStatus jobStatus) {}
}
```

Each controller tracks a set of jobs and maintains satisfaction bits on the
`JobStatus` object. When a controller's state changes (e.g., the device
connects to Wi-Fi), it notifies `JobSchedulerService` through the
`StateChangedListener` interface, which triggers a re-evaluation of pending
jobs.

### 30.2.6 JobStatus: Internal Job Representation

`JobStatus` is the internal representation of a scheduled job. It aggregates
the original `JobInfo` with runtime state tracked by the controllers:

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/job/
//     controllers/JobStatus.java

/**
 * Uniquely identifies a job internally.
 * Created from the public JobInfo object when it lands on the scheduler.
 * Contains current state of the requirements of the job, as well as a
 * function to evaluate whether it's ready to run.
 */
public final class JobStatus {
    // Explicit constraints share the JobInfo.CONSTRAINT_FLAG_* low bits
    public static final int CONSTRAINT_CHARGING = JobInfo.CONSTRAINT_FLAG_CHARGING;      // 1 << 0
    public static final int CONSTRAINT_BATTERY_NOT_LOW =
            JobInfo.CONSTRAINT_FLAG_BATTERY_NOT_LOW;                                     // 1 << 1
    public static final int CONSTRAINT_IDLE = JobInfo.CONSTRAINT_FLAG_DEVICE_IDLE;       // 1 << 2
    public static final int CONSTRAINT_STORAGE_NOT_LOW =
            JobInfo.CONSTRAINT_FLAG_STORAGE_NOT_LOW;                                     // 1 << 3

    // The remaining explicit constraints occupy the high bits
    public static final int CONSTRAINT_TIMING_DELAY = 1 << 31;
    public static final int CONSTRAINT_DEADLINE = 1 << 30;
    public static final int CONSTRAINT_CONNECTIVITY = 1 << 28;
    public static final int CONSTRAINT_CONTENT_TRIGGER = 1 << 26;

    // Implicit constraints the system adds on top of what the app requested
    public static final int CONSTRAINT_DEVICE_NOT_DOZING = 1 << 25;        // Implicit
    public static final int CONSTRAINT_WITHIN_QUOTA = 1 << 24;             // Implicit
    public static final int CONSTRAINT_PREFETCH = 1 << 23;
    public static final int CONSTRAINT_BACKGROUND_NOT_RESTRICTED = 1 << 22; // Implicit
    public static final int CONSTRAINT_FLEXIBLE = 1 << 21;                  // Implicit

    // The job is ready when all required constraints are satisfied
    public boolean isReady() {
        return isReady(mSatisfiedConstraintsOfInterest);
    }
}
```

The low four bits (`CONSTRAINT_CHARGING`, `CONSTRAINT_BATTERY_NOT_LOW`,
`CONSTRAINT_IDLE`, `CONSTRAINT_STORAGE_NOT_LOW`) are shared with the
`JobInfo.CONSTRAINT_FLAG_*` values an app sets directly. The high bits hold the
timing, connectivity, and content-trigger constraints. They also hold the
*implicit* constraints (`CONSTRAINT_DEVICE_NOT_DOZING`, `CONSTRAINT_WITHIN_QUOTA`,
`CONSTRAINT_BACKGROUND_NOT_RESTRICTED`, `CONSTRAINT_FLEXIBLE`). The system
layers these on regardless of what the app asked for. So a job that only set
a network constraint can still sit pending. Doze, quota, and background
restrictions are constraints too, and their own controllers evaluate them.

### 30.2.7 Job Scheduling Flow

```mermaid
sequenceDiagram
    participant App as Application
    participant JS as JobScheduler (client proxy)
    participant JSS as JobSchedulerService
    participant Store as JobStore
    participant Controllers as StateControllers
    participant Queue as PendingJobQueue
    participant CM as ConcurrencyManager
    participant Service as JobService (app process)

    App->>JS: schedule(JobInfo)
    JS->>JSS: schedule(JobInfo) [Binder IPC]
    JSS->>JSS: Validate JobInfo<br/>(permissions, limits)
    JSS->>Store: Add JobStatus
    Store->>Store: Persist to XML<br/>(/data/system/job/jobs.xml)

    JSS->>Controllers: maybeStartTrackingJobLocked()

    Note over Controllers: Time passes...<br/>Constraints become satisfied

    Controllers->>JSS: onControllerStateChanged()
    JSS->>JSS: Evaluate ready jobs
    JSS->>Queue: Add ready jobs
    Queue->>CM: assignJobsToContexts()
    CM->>Service: bindService() + onStartJob()

    Service-->>CM: jobFinished(needsReschedule)
    CM->>JSS: onJobCompleted()
    JSS->>Store: Remove or reschedule
```

### 30.2.8 JobStore: Persistence

`JobStore` persists scheduled jobs to XML so they survive reboots:

**Source path**: `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/JobStore.java`

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/job/
//     JobStore.java
package com.android.server.job;

// Jobs are stored at /data/system/job/jobs.xml
// The format is XML with each job's constraints, timing, and metadata
```

The file is written atomically using `AtomicFile` to prevent corruption during
unexpected shutdowns. At boot, `JobStore` reads this file to restore all
persisted jobs (those created with `setPersisted(true)`).

### 30.2.9 ConnectivityController: Network Constraints

The `ConnectivityController` tracks network state and evaluates whether each
job's network constraint is satisfied:

**Source path**: `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/ConnectivityController.java`

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/job/
//     controllers/ConnectivityController.java
package com.android.server.job.controllers;

// Tracks network types: NONE, ANY, UNMETERED, NOT_ROAMING, CELLULAR
// Uses ConnectivityManager.NetworkCallback to monitor changes
// Evaluates NetworkCapabilities for each job's requirements
```

The controller registers a `NetworkCallback` with `ConnectivityManager` and
re-evaluates all tracked jobs whenever the network state changes. It also
considers the app's data saver status and metered network policy.

### 30.2.10 QuotaController: Execution Quotas

The `QuotaController` enforces per-app execution time quotas based on standby
bucket assignments:

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/job/
//     controllers/QuotaController.java

// Legacy quota windows and limits per standby bucket:
// Active:     10 min / 10 min window  (effectively unlimited)
// Working:    10 min / 2 hour window
// Frequent:   10 min / 8 hour window
// Rare:       10 min / 24 hour window
// Restricted: 10 min / 24 hour window, max 10 jobs
```

The quota system tracks cumulative job execution time within rolling windows.
When an app exceeds its quota, its jobs are deferred until the window rolls
forward enough to make quota available again.

These numbers are *defaults*, not constants. `QuotaController.QcConstants` reads
every quota value from a `DeviceConfig` namespace, so Google can tune them per
release without a framework change. The source carries three generations of
defaults side by side -- `DEFAULT_LEGACY_*`, `DEFAULT_CURRENT_*`, and
`DEFAULT_LATEST_*` -- and the active set is chosen at runtime. In the Android 17
tree the "current"/"latest" defaults relax the windows noticeably compared to
the legacy values:

| Bucket | Legacy allowed / window | Current/latest allowed / window |
|--------|------------------------|---------------------------------|
| Active | 10 min / 10 min | 20 min / 60 min |
| Working | 10 min / 2 h | 10 min / 4 h |
| Frequent | 10 min / 8 h | 10 min / 12 h |
| Rare | 10 min / 24 h | 10 min / 24 h |
| Restricted | 10 min / 24 h, 10 jobs | 10 min / 24 h, 10 jobs |

Expedited jobs (EJs) get a separate budget tracked in the same controller. The
budget has its own per-bucket limits inside a rolling 24 hour window. For
example, the limit is 30 min for `ACTIVE`, 15 min for `WORKING`, 10 min for
`FREQUENT`/`RARE`, and 5 min for `RESTRICTED`. So a burst of expedited work does
not consume the regular job quota.

#### Job standby bucket quota enforcement

```mermaid
graph TD
    subgraph "Quota Enforcement"
        A["Job requests execution"] --> B{"Check standby<br/>bucket"}
        B --> C["Active<br/>(largest window)"]
        B --> D["Working"]
        B --> E["Frequent"]
        B --> F["Rare / Restricted<br/>(smallest budget)"]

        C --> G{"Within bucket's<br/>allowed-time and<br/>job-count quota?"}
        D --> G
        E --> G
        F --> G

        G -->|Yes| H["Allow execution"]
        G -->|No| I["Defer until quota<br/>replenishes"]
    end
```

### 30.2.11 FlexibilityController

The `FlexibilityController` manages the trade-off between job freshness and
system efficiency. It defines a set of `FLEXIBLE_CONSTRAINTS`. The system-wide
ones are charging, battery-not-low, and device-idle, plus the job-specific
connectivity constraint. The controller treats them as *soft* preferences early
in a job's life.

A freshly scheduled job is initially asked to satisfy all of them. This is so
that it runs at the most efficient moment, e.g. charging on Wi-Fi while idle. As the
job approaches its deadline, the controller progressively drops these flexible
constraints. By the fallback deadline, none of them are required and the job
can run regardless of device state. Jobs with no explicit deadline
fall back to `FcConfig.DEFAULT_FALLBACK_FLEXIBILITY_DEADLINE_MS`. This is what
lets JobScheduler hold low-urgency work for an opportune moment without ever
letting it starve.

### 30.2.12 JobConcurrencyManager

The `JobConcurrencyManager` controls how many jobs can run simultaneously:

**Source path**: `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/JobConcurrencyManager.java`

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/job/
//     JobConcurrencyManager.java
package com.android.server.job;

// Manages a pool of JobServiceContext objects (execution slots)
// Balances reserved slots across the WORK_TYPE_* categories
// Total concurrent slots depend on device RAM: low-RAM devices get 8;
// otherwise 16/20/32/40 by total memory (DEFAULT_CONCURRENCY_LIMIT)
```

The manager categorizes running jobs into the `WORK_TYPE_*` bitset and reserves
a number of concurrent execution slots for each. So lower-priority work cannot
starve higher-priority work:

| Work Type Constant | Meaning |
|-------------------|---------|
| `WORK_TYPE_TOP` | Job for an app in the `TOP` process state (active user) |
| `WORK_TYPE_FGS` | Job for an app at foreground-service state or higher |
| `WORK_TYPE_UI` | Job allowed to run as a user-initiated job (UIJ) |
| `WORK_TYPE_EJ` | Job allowed to run as an expedited job |
| `WORK_TYPE_BG` | Plain background job for the active user |
| `WORK_TYPE_BGUSER_IMPORTANT` | FGS/EJ/UIJ job for a fully backgrounded user |
| `WORK_TYPE_BGUSER` | Plain background job for a fully backgrounded user |

The two `BGUSER` types split concurrency between the currently active
user and other (background) users on a multi-user device. So jobs for a
background user cannot crowd out the foreground user's jobs.

### 30.2.13 JobService: Application-Side Implementation

Applications implement `JobService` to receive and execute scheduled jobs:

```java
public class MyJobService extends JobService {

    @Override
    public boolean onStartJob(JobParameters params) {
        // Called on the main thread when the job should start
        // Return true if work is ongoing (async)
        // Return false if work is already complete

        new Thread(() -> {
            try {
                doWork(params);
            } finally {
                // MUST call jobFinished when async work completes
                jobFinished(params, false /* needsReschedule */);
            }
        }).start();

        return true; // Work is asynchronous
    }

    @Override
    public boolean onStopJob(JobParameters params) {
        // Called when the system wants to stop the job
        // (constraint no longer satisfied, or preempted)
        // Return true to reschedule, false to drop

        cancelOngoingWork();
        return true; // Reschedule this job
    }
}
```

The service must be declared in the manifest with the `BIND_JOB_SERVICE`
permission:

```xml
<service
    android:name=".MyJobService"
    android:permission="android.permission.BIND_JOB_SERVICE"
    android:exported="false" />
```

### 30.2.14 Restrictions and Thermal Throttling

The `JobRestriction` class allows the system to block job execution based on
device conditions beyond normal constraints. The current restriction is thermal
status:

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/job/
//     restrictions/ThermalStatusRestriction.java
// Blocks jobs when device is in thermal throttling state
```

`ThermalStatusRestriction` extends the abstract `JobRestriction`. When the
device crosses thermal thresholds it stops affected jobs with
`INTERNAL_STOP_REASON_DEVICE_THERMAL`. In the Android 17 tree it reports a
*specific* pending reason -- `PENDING_JOB_REASON_DEVICE_STATE_THERMAL` -- instead
of the older generic `PENDING_JOB_REASON_DEVICE_STATE`. So an app that queries
why a job is stuck can now tell thermal throttling apart from other
device-state blocks. See §30.7 on the new pending-reason APIs.

**Source path**: `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/restrictions/`

### 30.2.15 Debugging JobScheduler

```bash
# Dump all scheduled jobs
adb shell dumpsys jobscheduler

# Dump jobs for a specific package
adb shell dumpsys jobscheduler | grep -A 20 "com.example.myapp"

# Force-run a specific job
adb shell cmd jobscheduler run -f com.example.myapp 42

# View job execution history
adb shell dumpsys jobscheduler | grep "completed"

# Check standby bucket for an app
adb shell am get-standby-bucket com.example.myapp

# Set standby bucket for testing
adb shell am set-standby-bucket com.example.myapp rare
```

---

## 30.3 AlarmManager

`AlarmManager` is the oldest background scheduling mechanism in Android,
predating `JobScheduler` by several years. It delivers time-based callbacks to
applications, either at a specific time or after a delay. Unlike `JobScheduler`,
`AlarmManager` is optimized for *time accuracy* rather than *constraint
satisfaction*.

### 30.3.1 Architecture

```mermaid
graph TD
    subgraph "Application Process"
        APP["App Code"] --> AM_CLIENT["AlarmManager<br/>(client proxy)"]
        RECEIVER["BroadcastReceiver<br/>or AlarmListener"]
    end

    subgraph "System Server"
        AM_CLIENT -->|"Binder IPC<br/>set(type, time, PI)"| AMS["AlarmManagerService"]
        AMS --> ALARM_STORE["Alarm Store<br/>(in-memory)"]
        AMS --> BATCHING["Alarm Batching<br/>Engine"]
        AMS --> KERNEL["Kernel Timer<br/>(timerfd / RTC)"]

        BATCHING --> POLICIES["Delivery Policies"]
        POLICIES --> APP_STANDBY["App Standby Policy"]
        POLICIES --> BATT_SAVER["Battery Saver Policy"]
        POLICIES --> DOZE["Device Idle Policy"]
    end

    KERNEL -->|"Timer fires"| AMS
    AMS -->|"Deliver alarm"| RECEIVER

    style AMS fill:#e1f5fe
    style BATCHING fill:#fff3e0
```

**Source path**: `frameworks/base/apex/jobscheduler/service/java/com/android/server/alarm/AlarmManagerService.java`

The `AlarmManagerService` is a large, complex service that has
evolved significantly over Android's history. Key imports reveal its
responsibilities:

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/alarm/
//     AlarmManagerService.java
package com.android.server.alarm;

// Key constants from the imports:
import static android.app.AlarmManager.ELAPSED_REALTIME;
import static android.app.AlarmManager.ELAPSED_REALTIME_WAKEUP;
import static android.app.AlarmManager.RTC;
import static android.app.AlarmManager.RTC_WAKEUP;
import static android.app.AlarmManager.FLAG_ALLOW_WHILE_IDLE;
import static android.app.AlarmManager.FLAG_IDLE_UNTIL;
import static android.app.AlarmManager.FLAG_WAKE_FROM_IDLE;
import static android.app.AlarmManager.FLAG_PRIORITIZE;
```

### 30.3.2 Alarm Types

Android supports four alarm types based on two dimensions: time base and wake
behavior:

| Type | Time Base | Wakes Device | Use Case |
|------|-----------|-------------|----------|
| `RTC_WAKEUP` | Wall clock (UTC) | Yes | Calendar events, scheduled notifications |
| `RTC` | Wall clock (UTC) | No | Non-urgent time-based updates |
| `ELAPSED_REALTIME_WAKEUP` | Time since boot | Yes | Periodic checks, heartbeats |
| `ELAPSED_REALTIME` | Time since boot | No | UI timers, non-critical periodic work |

The `_WAKEUP` variants will wake the device from sleep (Doze) to deliver the
alarm. Non-wakeup alarms are deferred until the device is already awake.

### 30.3.3 Exact vs. Inexact Alarms

This is one of the most important distinctions in alarm scheduling:

**Exact alarms** fire at precisely the requested time. They are intended for
user-facing commitments like calendar event notifications and medication
reminders.

```java
AlarmManager am = context.getSystemService(AlarmManager.class);

// Exact alarm -- fires at the precise time
am.setExact(AlarmManager.RTC_WAKEUP,
    triggerTimeMillis,
    pendingIntent);

// Exact alarm that can fire during Doze
am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP,
    triggerTimeMillis,
    pendingIntent);

// Alarm clock (shown to user, always fires on time)
am.setAlarmClock(
    new AlarmManager.AlarmClockInfo(triggerTimeMillis, showIntent),
    pendingIntent);
```

**Inexact alarms** allow the system to batch the alarm with nearby alarms,
reducing the number of device wake-ups:

```java
// Inexact alarm -- system may batch with nearby alarms
am.set(AlarmManager.ELAPSED_REALTIME_WAKEUP,
    SystemClock.elapsedRealtime() + 30 * 60 * 1000,
    pendingIntent);

// Inexact repeating alarm
am.setInexactRepeating(AlarmManager.ELAPSED_REALTIME_WAKEUP,
    SystemClock.elapsedRealtime() + 60 * 1000,
    AlarmManager.INTERVAL_HALF_HOUR,
    pendingIntent);

// Window alarm -- fires within a time window
am.setWindow(AlarmManager.ELAPSED_REALTIME_WAKEUP,
    triggerTime,
    windowLength,
    pendingIntent);
```

### 30.3.4 Exact Alarm Restrictions (API 31+)

Starting with Android 12 (API 31), exact alarms require the
`SCHEDULE_EXACT_ALARM` permission, which is a special permission the user can
revoke:

```xml
<uses-permission android:name="android.permission.SCHEDULE_EXACT_ALARM" />
```

Starting with Android 14 (API 34), the permission is **not granted by default**
for new installs. Apps must direct users to the special app access screen:

```java
// Check if exact alarms are allowed
if (!alarmManager.canScheduleExactAlarms()) {
    // Direct user to settings
    Intent intent = new Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM);
    startActivity(intent);
}
```

Exempt from the permission:

- Alarm clock apps (hold `SET_ALARM` permission + alarm clock role)
- System apps
- Apps using `setAlarmClock()` (always exempt, as they are user-visible)

The AlarmManagerService tracks exact alarm permission status:

```java
// From AlarmManagerService.java imports
import static com.android.server.alarm.Alarm.EXACT_ALLOW_REASON_ALLOW_LIST;
import static com.android.server.alarm.Alarm.EXACT_ALLOW_REASON_COMPAT;
import static com.android.server.alarm.Alarm.EXACT_ALLOW_REASON_LISTENER;
import static com.android.server.alarm.Alarm.EXACT_ALLOW_REASON_NOT_APPLICABLE;
import static com.android.server.alarm.Alarm.EXACT_ALLOW_REASON_PERMISSION;
import static com.android.server.alarm.Alarm.EXACT_ALLOW_REASON_POLICY_PERMISSION;
import static com.android.server.alarm.Alarm.EXACT_ALLOW_REASON_PRIORITIZED;
```

### 30.3.5 Alarm Batching

For inexact alarms, the system batches nearby alarms together to minimize
wake-ups:

#### Inexact alarm batching timeline

```mermaid
gantt
    title Alarm Batching
    dateFormat HH:mm
    axisFormat %H:%M

    section Without Batching
    App A alarm    :a1, 09:00, 1m
    App B alarm    :a2, 09:05, 1m
    App C alarm    :a3, 09:12, 1m
    App D alarm    :a4, 09:18, 1m
    App E alarm    :a5, 09:22, 1m

    section With Batching
    Batch 1 (A+B+C)  :b1, 09:12, 3m
    Batch 2 (D+E)    :b2, 09:22, 2m
```

Instead of waking the device 5 times, batching reduces it to 2 wake-ups.
The system creates time windows and aligns inexact alarms to the same window
boundary. `setWindow()` gives the developer some control over the acceptable
window size.

### 30.3.6 Idle Dispatch

The `AlarmManagerService` supports idle dispatch alarms that only fire during
Doze maintenance windows:

```java
// Flags from AlarmManagerService.java
FLAG_ALLOW_WHILE_IDLE          // Can fire during Doze (with quotas)
FLAG_ALLOW_WHILE_IDLE_COMPAT   // Compat mode for older targeting
FLAG_IDLE_UNTIL                // Schedules the next Doze state transition
FLAG_WAKE_FROM_IDLE            // Can wake device from Doze
FLAG_PRIORITIZE                // Gets priority delivery
```

Apps that need to fire alarms during Doze can use `setAndAllowWhileIdle()` or
`setExactAndAllowWhileIdle()`. A per-app quota rate-limits these, not a fixed
minimum interval. In the Android 17 tree the defaults in
`AlarmManagerService.Constants` allow `DEFAULT_ALLOW_WHILE_IDLE_QUOTA = 72`
while-idle alarm deliveries inside a `DEFAULT_ALLOW_WHILE_IDLE_WINDOW` of one
hour. This applies to apps that target modern API levels. Apps still on the older "compat"
behavior get only `DEFAULT_ALLOW_WHILE_IDLE_COMPAT_QUOTA = 7` per window. All of
these are `DeviceConfig`-tunable, so the exact ceiling can change per release.

### 30.3.7 Alarm Delivery Policies

Multiple policy layers can defer alarm delivery:

#### Alarm delivery policy checks

```mermaid
flowchart TD
    A["Alarm fires at<br/>requested time"] --> B{"Device Idle<br/>(Doze) Policy"}
    B -->|In Doze, not exempt| C["Defer to next<br/>maintenance window"]
    B -->|Not in Doze, or exempt| D{"Battery Saver<br/>Policy"}
    D -->|"Battery Saver on,<br/>not exempt"| E["Defer alarm"]
    D -->|OK| F{"App Standby<br/>Policy"}
    F -->|Bucket limit exceeded| G["Defer alarm"]
    F -->|Within quota| H{"Requester<br/>Policy"}
    H -->|App-specific block| I["Defer alarm"]
    H -->|OK| J["Deliver alarm<br/>to app"]
```

### 30.3.8 Listener-Based Alarms

Android 7.0 introduced `AlarmManager.OnAlarmListener` as an alternative to
`PendingIntent` for alarm delivery within the same process:

```java
AlarmManager am = getSystemService(AlarmManager.class);

// Listener-based alarm (no PendingIntent needed)
am.set(AlarmManager.ELAPSED_REALTIME,
    SystemClock.elapsedRealtime() + 5000,
    "my-alarm-tag",
    () -> {
        // This runs on the specified handler's thread
        Log.d("Alarm", "Alarm fired!");
    },
    handler);
```

Listener alarms are more efficient than `PendingIntent` alarms because they
avoid the IPC overhead of constructing and delivering a `PendingIntent`. However,
they only work while the app's process is alive.

### 30.3.9 AlarmManager vs. JobScheduler

| Feature | AlarmManager | JobScheduler |
|---------|-------------|-------------|
| Time precision | High (exact/window) | Low (deferred to optimal time) |
| Constraint support | None (time only) | Rich (network, charging, idle, ...) |
| Batching | System-managed for inexact | System-managed always |
| Persistence | Not across reboots (all alarms, including `setAlarmClock`, are lost; apps must reschedule on `ACTION_BOOT_COMPLETED`) | `setPersisted(true)` |
| Power efficiency | Lower (wake-ups) | Higher (batched, deferred) |
| Use case | Calendar events, alarms | Sync, upload, maintenance |
| API level | 1+ | 21+ |

**Rule of thumb**: Use `AlarmManager` only when you need to fire at a specific
time. For all other background work, use `JobScheduler` or `WorkManager`.

### 30.3.10 Debugging AlarmManager

```bash
# Dump all pending alarms
adb shell dumpsys alarm

# Dump alarms for a specific package
adb shell dumpsys alarm | grep -A 5 "com.example.myapp"

# Check exact alarm permission
adb shell appops get com.example.myapp SCHEDULE_EXACT_ALARM

# View alarm statistics
adb shell dumpsys alarm | grep -A 20 "Alarm Stats"

# Set the system wall clock (RTC alarms scheduled before this time will then be due)
adb shell cmd alarm set-time <epoch_millis>
```

---

## 30.4 WorkManager

WorkManager is an AndroidX library (not part of AOSP proper) that provides a
high-level API for deferrable, guaranteed background work. It is the
**recommended API** for most background work in modern Android applications. It
abstracts over `JobScheduler`, `AlarmManager`, and other mechanisms to provide
a unified, backward-compatible solution.

### 30.4.1 Why WorkManager Exists

The fragmentation of background execution APIs creates a problem for app
developers:

| API Level | Available Mechanism | Limitation |
|-----------|-------------------|------------|
| 1-13 | `AlarmManager` only | No constraints, no batching |
| 14-20 | `AlarmManager` + custom services | No constraint API |
| 21-22 | `JobScheduler` introduced | Limited constraints |
| 23+ | `JobScheduler` + Doze | Complex interaction |
| 26+ | Background service limits | Legacy code breaks |

WorkManager abstracts all of this:

#### WorkManager API-level delegation

```mermaid
flowchart TD
    A["App: WorkManager.enqueue(WorkRequest)"] --> B{API Level?}
    B -->|"API 23+"| C["Use JobScheduler"]
    B -->|"API 14-22"| D["Use AlarmManager +<br/>BroadcastReceiver"]

    C --> E["Work executes when<br/>constraints are met"]
    D --> E

    E --> F{Work succeeded?}
    F -->|Yes| G["Mark complete"]
    F -->|No, retryable| H["Reschedule with<br/>backoff policy"]
    F -->|No, failed| I["Mark failed,<br/>notify observers"]
```

### 30.4.2 Core Concepts

WorkManager introduces several key abstractions:

**WorkRequest**: Defines a unit of work with optional constraints and scheduling:

```java
// One-time work
OneTimeWorkRequest uploadWork = new OneTimeWorkRequest.Builder(UploadWorker.class)
    .setConstraints(new Constraints.Builder()
        .setRequiredNetworkType(NetworkType.UNMETERED)
        .setRequiresCharging(true)
        .build())
    .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
    .addTag("upload")
    .setInputData(new Data.Builder()
        .putString("file_path", "/sdcard/photo.jpg")
        .build())
    .build();

// Periodic work
PeriodicWorkRequest syncWork = new PeriodicWorkRequest.Builder(
        SyncWorker.class, 1, TimeUnit.HOURS)
    .setConstraints(new Constraints.Builder()
        .setRequiredNetworkType(NetworkType.CONNECTED)
        .build())
    .build();
```

**Worker**: The actual work implementation:

```java
public class UploadWorker extends Worker {
    public UploadWorker(Context context, WorkerParameters params) {
        super(context, params);
    }

    @Override
    public Result doWork() {
        String filePath = getInputData().getString("file_path");
        try {
            uploadFile(filePath);
            return Result.success();
        } catch (IOException e) {
            return Result.retry(); // Will be retried with backoff
        }
    }
}
```

**Work chaining**: Composing complex work graphs:

```java
WorkManager.getInstance(context)
    // First: download data (can run in parallel)
    .beginWith(Arrays.asList(downloadWork1, downloadWork2))
    // Then: process the downloaded data
    .then(processWork)
    // Finally: upload the result
    .then(uploadWork)
    .enqueue();
```

### 30.4.3 Architecture

```mermaid
graph TD
    subgraph "Application Code"
        APP["App"] --> WM["WorkManager.getInstance()"]
    end

    subgraph "WorkManager Library"
        WM --> IMPL["WorkManagerImpl"]
        IMPL --> PROCESSOR["Processor<br/>(runs Workers)"]
        IMPL --> SCHEDULER["Schedulers"]
        IMPL --> DB["WorkDatabase<br/>(Room / SQLite)"]

        SCHEDULER --> GREEDY["GreedyScheduler<br/>(immediate work)"]
        SCHEDULER --> SYSTEM["SystemJobScheduler<br/>(deferred work)"]
        SCHEDULER --> ALARM["SystemAlarmScheduler<br/>(legacy fallback)"]

        SYSTEM --> JS["JobScheduler<br/>(system service)"]
        ALARM --> AM["AlarmManager<br/>(system service)"]
    end

    subgraph "System Services"
        JS --> JSS["JobSchedulerService"]
        AM --> AMS["AlarmManagerService"]
    end

    style IMPL fill:#e8f5e9
    style DB fill:#fff3e0
```

Key architectural decisions:

1. **Room database for persistence**: WorkManager stores all work requests in a
   Room (SQLite) database. This ensures work survives process death and device
   reboots.

2. **Scheduler delegation**: On API 23+, WorkManager creates a `JobInfo` for
   each deferred `WorkRequest` and delegates scheduling to `JobScheduler`. On
   older APIs, it uses `AlarmManager` with `BroadcastReceiver`.

3. **Greedy scheduler**: For work with no constraints, WorkManager's
   `GreedyScheduler` runs the work immediately without involving
   `JobScheduler`.

4. **Observable work**: WorkManager returns `LiveData<WorkInfo>` or `Flow<WorkInfo>`
   that applications can observe to track work progress and completion.

### 30.4.4 WorkManager + JobScheduler Integration

When WorkManager delegates to JobScheduler, it creates a JobInfo that maps
the WorkRequest's constraints:

| WorkManager Constraint | JobInfo Equivalent |
|----------------------|-------------------|
| `NetworkType.CONNECTED` | `setRequiredNetworkType(NETWORK_TYPE_ANY)` |
| `NetworkType.UNMETERED` | `setRequiredNetworkType(NETWORK_TYPE_UNMETERED)` |
| `requiresCharging()` | `setRequiresCharging(true)` |
| `requiresDeviceIdle()` | `setRequiresDeviceIdle(true)` |
| `requiresBatteryNotLow()` | `setRequiresBatteryNotLow(true)` |
| `requiresStorageNotLow()` | `setRequiresStorageNotLow(true)` |

WorkManager's `SystemJobService` (which extends `JobService`) receives the
callback from `JobSchedulerService` and dispatches it to the appropriate
`Worker`.

### 30.4.5 Work States

```mermaid
stateDiagram-v2
    [*] --> ENQUEUED: enqueue
    ENQUEUED --> RUNNING: Constraints met
    RUNNING --> SUCCEEDED: Result.success
    RUNNING --> FAILED: Result.failure
    RUNNING --> ENQUEUED: Result.retry
    ENQUEUED --> BLOCKED: depends on<br/>unfinished work
    BLOCKED --> ENQUEUED: dependencies<br/>complete
    ENQUEUED --> CANCELLED: cancel
    RUNNING --> CANCELLED: cancel
    BLOCKED --> CANCELLED: cancel
    SUCCEEDED --> [*]
    FAILED --> [*]
    CANCELLED --> [*]
```

### 30.4.6 Unique Work

WorkManager supports unique work to prevent duplicate scheduling:

```java
// Unique one-time work
WorkManager.getInstance(context).enqueueUniqueWork(
    "sync-data",                              // Unique name
    ExistingWorkPolicy.REPLACE,               // KEEP, REPLACE, or APPEND
    oneTimeWorkRequest);

// Unique periodic work
WorkManager.getInstance(context).enqueueUniquePeriodicWork(
    "periodic-sync",
    ExistingPeriodicWorkPolicy.KEEP,          // KEEP or UPDATE
    periodicWorkRequest);
```

This prevents the common bug of scheduling duplicate periodic work every time
the app launches.

### 30.4.7 Expedited Work

For time-sensitive work on API 31+, WorkManager supports expedited work that
maps to JobScheduler's expedited jobs:

```java
OneTimeWorkRequest urgentWork = new OneTimeWorkRequest.Builder(UrgentWorker.class)
    .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
    .build();

WorkManager.getInstance(context).enqueue(urgentWork);
```

On API 31+, this uses `JobInfo.Builder.setExpedited(true)`. On older APIs,
WorkManager falls back to a foreground service.

### 30.4.8 Long-Running Work

For work that may exceed the standard 10-minute execution limit:

```java
public class LongUploadWorker extends CoroutineWorker {
    @Override
    public ForegroundInfo getForegroundInfo() {
        return new ForegroundInfo(
            NOTIFICATION_ID,
            createNotification("Uploading..."),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC);
    }

    @Override
    public Result doWork() {
        setForeground(getForegroundInfo());
        // This work can now run for an extended time
        performLongUpload();
        return Result.success();
    }
}
```

The worker calls `setForeground()`. As a result, the worker is promoted to a foreground
service, which is exempt from the standard execution time limit.

---

## 30.5 Foreground Services

Foreground services are services that perform work the user is actively aware
of, indicated by a persistent notification in the notification shade. They are
exempt from background execution limits and can run indefinitely, but they come
with increasing restrictions in modern Android versions.

### 30.5.1 Creating a Foreground Service

```java
public class MusicService extends Service {
    private static final int NOTIFICATION_ID = 1;
    private static final String CHANNEL_ID = "music_playback";

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        Notification notification = new NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("Playing Music")
            .setContentText("Artist - Song Title")
            .setSmallIcon(R.drawable.ic_music_note)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build();

        // Must call promptly after startForegroundService()
        // (30-second platform default timeout; see 30.5.7)
        startForeground(NOTIFICATION_ID, notification,
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK);

        return START_STICKY;
    }
}
```

Starting a foreground service:

```java
// From Android 8.0+, use startForegroundService()
Intent serviceIntent = new Intent(context, MusicService.class);

if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
    context.startForegroundService(serviceIntent);
} else {
    context.startService(serviceIntent);
}
```

### 30.5.2 Foreground Service Types (API 29+)

Android 10 introduced mandatory foreground service types. Android 14 (API 34)
made the `foregroundServiceType` attribute required in the manifest.

| Type | Constant | Use Case | Required Permission |
|------|----------|----------|-------------------|
| Camera | `camera` | Camera preview, video recording | `FOREGROUND_SERVICE_CAMERA` |
| Connected Device | `connectedDevice` | Bluetooth, USB, companion device | `FOREGROUND_SERVICE_CONNECTED_DEVICE` |
| Data Sync | `dataSync` | Cloud sync, backup | `FOREGROUND_SERVICE_DATA_SYNC` |
| Health | `health` | Fitness tracking, heart rate | `FOREGROUND_SERVICE_HEALTH` |
| Location | `location` | Navigation, location tracking | `FOREGROUND_SERVICE_LOCATION` + `ACCESS_*_LOCATION` |
| Media Playback | `mediaPlayback` | Music, podcast, audio book | `FOREGROUND_SERVICE_MEDIA_PLAYBACK` |
| Media Processing | `mediaProcessing` | Video/photo editing and processing (6 hour limit) | `FOREGROUND_SERVICE_MEDIA_PROCESSING` |
| Media Projection | `mediaProjection` | Screen capture, casting | `FOREGROUND_SERVICE_MEDIA_PROJECTION` |
| Microphone | `microphone` | Voice recording, VoIP | `FOREGROUND_SERVICE_MICROPHONE` |
| Phone Call | `phoneCall` | VoIP, calling apps | `FOREGROUND_SERVICE_PHONE_CALL` |
| Remote Messaging | `remoteMessaging` | Messaging on companion device | `FOREGROUND_SERVICE_REMOTE_MESSAGING` |
| Short Service | `shortService` | Brief user-initiated work (< 3 min) | None |
| Special Use | `specialUse` | Cases not covered above | `FOREGROUND_SERVICE_SPECIAL_USE` |
| System Exempted | `systemExempted` | System apps only | (System only) |

```xml
<!-- In AndroidManifest.xml -->
<service
    android:name=".MusicService"
    android:foregroundServiceType="mediaPlayback"
    android:exported="false">
</service>

<!-- Required permission -->
<uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
<uses-permission android:name="android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK" />
```

### 30.5.3 Foreground Service Lifecycle

```mermaid
sequenceDiagram
    participant App as Application
    participant AMS as ActivityManagerService
    participant NMS as NotificationManagerService
    participant FGS as Foreground Service

    App->>AMS: startForegroundService(intent)
    AMS->>AMS: Create/start service
    AMS->>AMS: Arm startForeground timeout (30s default)
    AMS->>FGS: onStartCommand()

    FGS->>AMS: startForeground(id, notification, type)
    AMS->>AMS: Cancel startForeground timeout
    AMS->>NMS: Post foreground notification
    NMS->>NMS: Show persistent notification

    Note over FGS: Service runs indefinitely<br/>with notification visible

    FGS->>AMS: stopForeground(STOP_FOREGROUND_REMOVE)
    AMS->>NMS: Remove notification
    FGS->>AMS: stopSelf()
    AMS->>FGS: onDestroy()
```

### 30.5.4 Background Start Restrictions (API 31+)

Android 12 introduced restrictions on starting foreground services from the
background. Apps cannot call `startForegroundService()` when they are in the
background unless they have a valid exemption:

| Exemption | Description |
|-----------|-------------|
| High-priority FCM | App received a high-priority push message |
| Alarm/AlarmClock | App's alarm just fired |
| Geofence/Activity transition | Location-related trigger |
| System broadcast | Certain system broadcasts (boot, locale change) |
| `SYSTEM_ALERT_WINDOW` | App has overlay permission |
| Companion device | App manages a companion device |
| `START_ACTIVITIES_FROM_BACKGROUND` | Privileged permission |

Apps without an exemption should use `WorkManager` with `setExpedited()` or
`setForeground()` instead.

### 30.5.5 Short Service (API 34+)

Android 14 introduced the `shortService` foreground service type for brief
user-initiated operations. These operations need to run in the foreground, but
only for a short time (under 3 minutes):

```java
// Start a short foreground service
startForeground(NOTIFICATION_ID, notification,
    ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE);

// System will call onTimeout() after approximately 3 minutes
@Override
public void onTimeout(int startId, int fgsType) {
    // Must stop the service or upgrade to a longer type
    stopSelf();
}
```

Short services have fewer permission requirements than other types, making them
suitable for one-off operations like sending a message or processing a payment.

### 30.5.6 Data Sync Foreground Service Timeout (API 35+)

Starting with Android 15, `dataSync` foreground services have a timeout of
approximately 6 hours. After the timeout, the system calls `onTimeout()` and
the service must stop or convert to a different type. This prevents indefinite
data sync services that buggy code may have abandoned.

The same release added the `mediaProcessing` type (`ServiceInfo.java` value
`1 << 13`) for video and photo editing. This type also carries a 6 hour limit
and the same `onTimeout()` contract. In `ActiveServices`, the active timeout is
driven by `mDataSyncFgsTimeoutDuration` and the matching media-processing
constant, so both long-running types share the same enforcement path:

```java
// frameworks/base/services/core/java/com/android/server/am/ActiveServices.java
if ((foregroundServiceType & ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING)
        == ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING) {
    fgsType = ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING;
    // ... timeout = mAm.mConstants.mMediaProcessingFgsTimeoutDuration
}
```

The `shortService` timeout is enforced through a separate
`SERVICE_SHORT_FGS_TIMEOUT_MSG` handler message with its own
`OOM_ADJ_REASON_SHORT_FGS_TIMEOUT` adjustment. This reflects that short services
are meant to last minutes rather than hours.

### 30.5.7 Foreground Service ANR

If a foreground service does not call `startForeground()` in time after
`startForegroundService()`, the system generates a
`ForegroundServiceDidNotStartInTimeException` crash. Developer guidance is to
call `startForeground()` within a few seconds. The platform-enforced window is
longer. The AOSP default is 30 seconds
(`DEFAULT_SERVICE_START_FOREGROUND_TIMEOUT_MS` in
`frameworks/base/services/core/java/com/android/server/am/ActivityManagerConstants.java`,
tunable via `DeviceConfig` as `mServiceStartForegroundTimeoutMs`). A further
10 second ANR delay
(`DEFAULT_SERVICE_START_FOREGROUND_ANR_DELAY_MS`) passes before `ActiveServices`
actually throws. On API 31+, this is a
`ForegroundServiceStartNotAllowedException` if the app attempts to start from
the background without an exemption.

#### Foreground service timeout and ANR flow

```mermaid
flowchart TD
    A["startForegroundService()"] --> B["startForeground timeout armed<br/>(30s AOSP default)"]
    B --> C{"startForeground()<br/>called in time?"}
    C -->|Yes| D["Service runs normally"]
    C -->|No| E["After extra 10s ANR delay:<br/>ForegroundServiceDidNotStartInTimeException"]
```

### 30.5.8 Notification Requirements

Every foreground service must have a visible notification:

```java
// Create notification channel (required API 26+)
NotificationChannel channel = new NotificationChannel(
    CHANNEL_ID,
    "Background Service",
    NotificationManager.IMPORTANCE_LOW);  // LOW = no sound
channel.setDescription("Shows when the service is active");
notificationManager.createNotificationChannel(channel);

// Build the notification
Notification notification = new NotificationCompat.Builder(this, CHANNEL_ID)
    .setContentTitle("Syncing Data")
    .setContentText("Uploading 42 files...")
    .setSmallIcon(R.drawable.ic_sync)
    .setOngoing(true)                    // Cannot be swiped away
    .setProgress(100, 42, false)         // Show progress bar
    .addAction(R.drawable.ic_cancel, "Cancel",
        cancelPendingIntent)             // User can cancel
    .build();
```

The notification serves a dual purpose. It informs the user about ongoing work.
It also provides accountability: if a user sees an unexpected notification, they
know which app is consuming resources and can stop it.

### 30.5.9 User-Visible Foreground Service Notifications

Since Android 13 (API 33), the Foreground Services Task Manager
(`FgsManagerController` in SystemUI, at
`frameworks/base/packages/SystemUI/src/com/android/systemui/qs/FgsManagerController.kt`)
adds an "Active apps" affordance to the notification shade. It lists the apps
that currently run foreground services, each with a Stop button. This gives
users control over misbehaving apps, and they do not need to navigate to
Settings.

---

## 30.6 Broadcast Restrictions

Broadcasts are the event system of Android: they notify apps about system
events (network changes, battery state, screen on/off) and enable inter-app
communication. However, implicit broadcasts -- those sent to any registered
receiver rather than a specific component -- are a major source of background
wake-ups.

### 30.6.1 The Implicit Broadcast Problem

Consider `ACTION_CONNECTIVITY_CHANGE`. Before Android 7.0, every app that
registered a manifest receiver for this broadcast was woken up every time the
network changed. With hundreds of apps installed, a single Wi-Fi toggle could
launch 50+ application processes simultaneously.

#### Implicit broadcast wake-up fan-out

```mermaid
graph TD
    EVENT["Wi-Fi Connected"] --> SYSTEM["System sends<br/>ACTION_CONNECTIVITY_CHANGE"]
    SYSTEM --> APP1["App 1 wakes up"]
    SYSTEM --> APP2["App 2 wakes up"]
    SYSTEM --> APP3["App 3 wakes up"]
    SYSTEM --> APP4["App 4 wakes up"]
    SYSTEM --> DOTS["... 46 more apps ..."]
    SYSTEM --> APP50["App 50 wakes up"]

    style EVENT fill:#ffcdd2
    style SYSTEM fill:#ffcdd2
```

### 30.6.2 Broadcast Restrictions Timeline

| Version | API | Restriction |
|---------|-----|------------|
| 7.0 | 24 | `CONNECTIVITY_ACTION` no longer delivered to manifest receivers |
| 7.0 | 24 | `ACTION_NEW_PICTURE`, `ACTION_NEW_VIDEO` restricted |
| 8.0 | 26 | Most implicit broadcasts blocked for manifest receivers |
| 8.0 | 26 | Explicit exceptions list for essential broadcasts |

### 30.6.3 Explicit vs. Implicit Broadcasts

**Implicit broadcasts** target any receiver that matches the intent filter:

```xml
<!-- This manifest receiver NO LONGER WORKS for most broadcasts (API 26+) -->
<receiver android:name=".NetworkChangeReceiver">
    <intent-filter>
        <action android:name="android.net.conn.CONNECTIVITY_CHANGE" />
    </intent-filter>
</receiver>
```

**Explicit broadcasts** target a specific component:

```java
// This still works -- explicit broadcast to a specific receiver
Intent intent = new Intent(context, MyReceiver.class);
intent.setAction("com.example.MY_ACTION");
context.sendBroadcast(intent);
```

### 30.6.4 Exempt Broadcasts

Certain system broadcasts are exempt from the implicit broadcast restriction
because they are essential for correct app behavior. The exempt list includes:

| Broadcast | Reason for Exemption |
|-----------|---------------------|
| `ACTION_BOOT_COMPLETED` | Apps need to restore alarms/state after boot |
| `ACTION_LOCALE_CHANGED` | Apps need to refresh locale-dependent caches |
| `ACTION_MY_PACKAGE_REPLACED` | App needs to know when it was updated |
| `ACTION_PACKAGE_ADDED/REMOVED` | Package management |
| `ACTION_TIMEZONE_CHANGED` | Time-sensitive apps need immediate notification |
| `ACTION_TIME_SET` | Similar to timezone changes |
| `USB_DEVICE_ATTACHED` | USB accessory apps |
| `ACTION_HEADSET_PLUG` | Audio apps need to know about audio routing |
| `ACTION_CONNECTION_STATE_CHANGED` (Bluetooth) | Companion device apps |

### 30.6.5 Alternatives to Implicit Broadcasts

For each restricted implicit broadcast, Android provides a recommended
alternative:

| Restricted Broadcast | Alternative |
|---------------------|-------------|
| `CONNECTIVITY_CHANGE` | `JobScheduler` with `setRequiredNetworkType()` or `ConnectivityManager.registerNetworkCallback()` |
| `ACTION_POWER_CONNECTED/DISCONNECTED` | `JobScheduler` with `setRequiresCharging()` |
| `ACTION_NEW_PICTURE/VIDEO` | `JobScheduler` with `addTriggerContentUri()` for `MediaStore` |
| Custom periodic wake-ups | `WorkManager` with `PeriodicWorkRequest` |

### 30.6.6 Context-Registered Receivers

While manifest-registered receivers are restricted for implicit broadcasts,
**context-registered receivers** (registered with `registerReceiver()`) are not:

```java
// Context-registered receivers still work for all broadcasts
// But only while the app process is alive
BroadcastReceiver receiver = new BroadcastReceiver() {
    @Override
    public void onReceive(Context context, Intent intent) {
        // Handle connectivity change
    }
};

IntentFilter filter = new IntentFilter(ConnectivityManager.CONNECTIVITY_ACTION);
registerReceiver(receiver, filter);

// Must unregister to avoid leaks
unregisterReceiver(receiver);
```

The key difference: context-registered receivers only work while the app is
already running. They do not launch the app from a stopped state.
This is the core of the restriction's effectiveness -- it prevents broadcast
storms from launching dozens of dormant apps.

### 30.6.7 Ordered and Sticky Broadcasts

Android also supports ordered broadcasts (where receivers process the broadcast
in priority order and can abort it) and sticky broadcasts (deprecated). The
restriction rules apply equally to all broadcast types -- the restriction is
about the *receiver registration mechanism* (manifest vs. context), not the
broadcast type.

### 30.6.8 Protected Broadcasts

System services can declare broadcasts as "protected", meaning only the system
can send them:

```xml
<!-- In the framework's AndroidManifest.xml -->
<protected-broadcast android:name="android.intent.action.BOOT_COMPLETED" />
<protected-broadcast android:name="android.intent.action.LOCALE_CHANGED" />
```

If a non-system app tries to send a protected broadcast, the system logs a
warning and may reject it.

---

## 30.7 Android 17 Background Execution Changes

The Android 17 source tree refines background scheduling rather than rebuilding
it. The JobScheduler controller architecture, the AlarmManager service, and the
foreground-service rules are all the same shapes described above. What changed is
mostly *diagnostics*, *multi-user correctness*, and a set of feature flags that
fine-tune batching and quotas.

Most of these behaviors are gated by an `aconfig`
flag, the AOSP mechanism for shipping a change behind a runtime toggle. A few are
not. For instance, the start-user-before-alarm feature in §30.7.8 is guarded by a
config resource bool plus a multi-user check. It has no aconfig flag.

### 30.7.1 The aconfig Flags Behind the Scheduler

Background scheduling exposes its flags in four `aconfig` files inside the
jobscheduler APEX. The framework-side flags (in the `backstage_power` namespace)
gate new public APIs; the service-side flags gate internal behavior.

| aconfig file | Scope |
|--------------|-------|
| `framework/aconfig/job.aconfig` | New `JobScheduler`/`JobInfo` APIs |
| `framework/aconfig/alarm.aconfig` | `AlarmManager` listener/quota behavior |
| `service/aconfig/job.aconfig` | Internal job batching and limits |
| `service/aconfig/device_idle.aconfig` | Doze (`DeviceIdleController`) tuning |

**Source path**: `frameworks/base/apex/jobscheduler/framework/aconfig/` and
`frameworks/base/apex/jobscheduler/service/aconfig/`

### 30.7.2 New Pending-Reason Diagnostics APIs

Historically the only way to ask why a job had not run was
`JobScheduler.getPendingJobReason(int jobId)`, which returns a single reason even
when several constraints are unmet. Android 17 supersedes it. The method is not
formally `@Deprecated`, but an `@apiNote` now steers callers to
`getPendingJobReasons(int)`. Android 17 also adds three richer APIs, declared in
`frameworks/base/apex/jobscheduler/framework/java/android/app/job/JobScheduler.java`:

```java
// Returns ALL the reasons a job is currently pending, not just one.
@NonNull @PendingJobReason
public int[] getPendingJobReasons(int jobId);

// A truncated time-stamped history of why the job was pending.
// Not persisted across reboots.
@NonNull
public List<PendingJobReasonsInfo> getPendingJobReasonsHistory(int jobId);

// An aggregated view: each PENDING_JOB_REASON_* mapped to the total
// time the job spent pending for that reason over its lifetime.
@NonNull
public Map<Integer, Duration> getPendingJobReasonStats(int jobId);
```

`getPendingJobReasons()` and `getPendingJobReasonsHistory()` map to
`get_pending_job_reasons_api` and `get_pending_job_reasons_history_api` in
`frameworks/base/apex/jobscheduler/framework/aconfig/job.aconfig:27-41`.
`getPendingJobReasonStats()` originated behind
`get_pending_job_reason_stats_api`, which has since graduated with its code
references removed (`job.aconfig:69-91`).

The companion `enhanced_pending_and_stop_reasons_api` flag adds more specific
reason codes. For example, the thermal `JobRestriction` now reports
`PENDING_JOB_REASON_DEVICE_STATE_THERMAL` instead of the generic
`PENDING_JOB_REASON_DEVICE_STATE` (see §30.2.14). With this, an app can
distinguish thermal throttling from doze or other device-state blocks. Because
none of this history is persisted across reboots, it is meant for live
debugging, not long-term telemetry.

#### Pending job reason diagnostic APIs

```mermaid
flowchart TD
    A["App: my job won't run"] --> B["getPendingJobReasons(jobId)"]
    B --> C["int array of every<br/>unmet constraint right now"]
    A --> D["getPendingJobReasonsHistory(jobId)"]
    D --> E["timestamped snapshots<br/>(truncated, not persisted)"]
    A --> F["getPendingJobReasonStats(jobId)"]
    F --> G["reason to total-time-pending map<br/>(which constraint hurt most)"]

    style C fill:#e8f5e9
    style E fill:#e8f5e9
    style G fill:#e8f5e9
```

### 30.7.3 Debug Tags and Trace Tags on Jobs

The `job_debug_info_apis` flag adds developer-attached metadata to jobs.
`JobInfo.Builder.addDebugTag(String)` attaches free-form debug tags (up to 32
per job, 127 characters each, no PII). `setTraceTag(String)` attaches a
single tag that appears in system traces. These tags surface in
`dumpsys jobscheduler` and in the Perfetto job-tracing events (§30.7.4). This
makes it far easier to tell which of an app's many scheduled jobs is which
during diagnosis of scheduling problems:

```java
// frameworks/base/apex/jobscheduler/framework/java/android/app/job/JobInfo.java
new JobInfo.Builder(JOB_ID, component)
    .addDebugTag("nightly-photo-sync")
    .setTraceTag("photo-sync")
    .build();
```

### 30.7.4 Perfetto Job Tracing

Android 17 routes JobScheduler's tracing through the external Perfetto SDK. The
new `JobPerfettoTracer` (`JobPerfettoTracer.java`, Copyright 2025) is created in
the `JobSchedulerService` constructor. It emits an instant trace event for each
job's lifecycle, tagged with the job's component and any trace tag. This replaces
the older ad hoc `Trace` calls. In Android 17 QPR2, `JobPerfettoTracer` also
supports interned job-name strings (`intern_job_names_in_perfetto`) and logs
pending reasons and durations via `addIntArrayField()` and
`addLongArrayField()`.

**Source path**: `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/JobPerfettoTracer.java`

### 30.7.5 Abandoned-Job Detection

A long-standing failure mode is an app that returns `true` from `onStartJob()`
(a promise of async work) but never calls `jobFinished()`. The job's execution
context stays held until it times out, which wastes a concurrency slot.
Abandoned-job detection originated behind `handle_abandoned_jobs`. In Android 17
QPR2, that flag is graduated and removed from code. When `JobServiceContext`
times out a job, it checks `executing.isAbandoned()` directly unless opted out:

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/job/
//     JobServiceContext.java:1558-1567
if (executing != null
        && !CompatChanges.isChangeEnabled(
                OVERRIDE_HANDLE_ABANDONED_JOBS, executing.getSourceUid())
        && executing.isAbandoned()) {
    final String abandonedMessage = " and maybe abandoned";
    stopReason = JobParameters.STOP_REASON_TIMEOUT_ABANDONED;
    internalStopReason = JobParameters.INTERNAL_STOP_REASON_TIMEOUT_ABANDONED;
    stopMessage.append(abandonedMessage);
    debugStopReason.append(abandonedMessage);
}
```

The `STOP_REASON_TIMEOUT_ABANDONED` reason lets the scheduler count repeated
abandoned failures (`JobStatus.getNumAbandonedFailures()`). A `CompatChanges`
gate (`OVERRIDE_HANDLE_ABANDONED_JOBS`) still allows per-UID opt-out. In QPR2,
`non_blocking_abandoned_jobs` also lets `JobParameters.JobCleanupCallback` invoke
`handleAbandonedJobAsync()` instead of blocking `FinalizerDaemon` on binder
IPC (`JobParameters.java:892-896`).

### 30.7.6 Smarter Job Batching

Two service-side flags in `service/aconfig/job.aconfig` tune *when* ready jobs
actually start, trading a little latency for fewer wakeups:

- `batch_connectivity_jobs_per_network`: connectivity-constrained jobs are held
  until several are ready (or the network is already active), so a radio wakeup
  serves many jobs at once. Non-connectivity jobs in the `ACTIVE` bucket skip
  forced batching (`JobSchedulerService.java:3992-4000`).
- `do_not_force_rush_execution_at_boot`: the scheduler no longer force-rushes job
  execution immediately after boot, smoothing the post-boot CPU and I/O spike.

In Android 17 QPR2, `wear_charging_batch_delay` (enabled in `cp4a`) adds
`WearMaybeReadyJobQueuePolicyApplier` (`JobSchedulerService.java:4208-4226`) to
shorten batch delays on Wear OS devices while charging. Two quota flags cap
how much an app can demand: `enforce_proxied_jobs_limit` bounds indirect jobs
(such as `SyncManager`), and `limit_per_uid_cumulative_workitem_size` bounds
`JobWorkItem` memory. Appending the offending job name to slow-response ANR
messages is now unconditional (`JobServiceContext.java:1660`).

### 30.7.7 User-Initiated Job Notifications

User-initiated jobs (UIJs) must show a notification while they run, similar to a
foreground service. This is not new in Android 17. The centralized
`JobNotificationCoordinator` (`JobNotificationCoordinator.java`, Copyright 2022)
shipped alongside UIJs themselves in Android 14 (API 34). It maps each running UIJ
to the app notification it is attached to. It marks the notification with a
user-initiated-job flag through `NotificationManagerInternal`. It also restricts
the app from silently dismissing a UIJ's notification while the job runs.

This way, the user always retains a visible, actionable indicator (and a way to
stop the work). The association -- and, where appropriate, the notification itself -- is torn
down when the job stops or completes, via `removeNotificationAssociation()`
called from `JobServiceContext`. Android 17 inherits
this coordinator unchanged. It is covered here because it underpins the UIJ
behavior the rest of this chapter relies on.

**Source path**: `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/JobNotificationCoordinator.java`

### 30.7.8 Starting a User Before Its Alarm Fires

On multi-user and private-space devices, an app can belong to a *stopped* user.
Its alarm could be missed, because the user (and thus the app) was not
running when the alarm time arrived. Android 17 closes this gap with the
`UserWakeupStore` (`UserWakeupStore.java`, Copyright 2024).

The feature is not
behind an aconfig flag. `AlarmManagerService` sets `mStartUserBeforeScheduledAlarms`
only when `UserManager.supportsMultipleUsers()` is true *and* the config resource
bool `config_allowAlarmsOnStoppedUsers` is set (AlarmManagerService.java:1674-1676).
When it is enabled, `AlarmManagerService` records, per user, the earliest time that
user has an alarm due. It also persists the set of user IDs with pending alarms
to an XML file under the system data directory:

```java
// frameworks/base/apex/jobscheduler/service/java/com/android/server/alarm/
//     AlarmManagerService.java
mUserWakeupStore.addUserWakeup(userId, convertToElapsed(...));
// ... at delivery time, the affected users are started first:
final int[] userIds = mUserWakeupStore.getUserIdsToWakeup(nowELAPSED);
```

Because the list is persisted, a user with a scheduled alarm can be started even
after a device reboot. The store also deliberately staggers consecutive user
starts (a fixed delay between them). This way, the system does not try to start
several stopped users at the same instant. This is primarily what makes scheduled alarms
reliable for private-space and secondary-profile apps.

#### Stopped-user alarm persistence and staggered wakeup

```mermaid
sequenceDiagram
    participant App as App (stopped user)
    participant AMS as AlarmManagerService
    participant Store as UserWakeupStore
    participant UM as User lifecycle

    App->>AMS: setExact(...) before user stops
    AMS->>Store: addUserWakeup(userId, triggerElapsed)
    Store->>Store: persist user IDs to XML
    Note over AMS,Store: device reboots or user stops
    AMS->>Store: getUserIdsToWakeup(now)
    Store-->>AMS: userIds due now
    AMS->>UM: start those users (staggered)
    UM-->>AMS: user running
    AMS->>App: deliver alarm
```

### 30.7.9 AlarmManager Listener and Quota Flags

The `alarm.aconfig` flags refine while-idle behavior:

- `allow_listeners_while_idle`: `OnAlarmListener`-based alarms (the in-process
  variant from §30.3.8) can now be allowed to fire during doze under the
  while-idle quota. They have their own `DEFAULT_ALLOW_WHILE_IDLE_LISTENER_QUOTA`
  (72 per window). This matches what `PendingIntent` while-idle alarms already
  had.
- `allow_alarms_with_relaxed_quota`: certain allow-while-idle listener alarms are
  granted a relaxed quota path, checked in `AlarmManagerService` at delivery time
  via `Flags.allowAlarmsWithRelaxedQuota()`.

### 30.7.10 Doze Tuning Flags

The `device_idle.aconfig` flags adjust Doze behavior without changing its state
machine (§30.1.5):

- `quick_doze_on_lid_close`: enter Quick Doze when a `FEATURE_PC` desktop
  device closes its lid (`DeviceIdleController.java:2808-2811`), rather than
  waiting for the stationary timer.
- `support_allow_while_idle_quota_zero`: allow `AlarmManagerService` to set
  while-idle quotas to `0` on `FEATURE_PC` devices
  (`AlarmManagerService.java:799, 820-851`).
- `enable_non_scheduled_exit_from_idle_pending`: fall through `IDLE_PENDING`
  into `SENSING` when `IDLE_AFTER_INACTIVE_TIMEOUT` is `0`
  (`DeviceIdleController.java:3997-4007`).
- `stop_power_save_temp_whitelist_broadcast`: stop sending the
  `POWER_SAVE_TEMP_WHITELIST_CHANGED` broadcast while keeping internal handler
  notifications (`DeviceIdleController.java:4579-4586`).
- `remove_idle_location`: disable location prefetch in `DeviceIdleController`
  (`DeviceIdleController.java:2606-2609`).

None of these flags change the public alarm or job APIs. They give the platform
knobs to tune the Doze and standby battery trade-off.

---

## 30.8 Android 17 QPR2 Background & Reboot Scheduling Updates

Android 17 QPR2 (`android-17.0.0_r2`, SDK `37.2`) introduces desktop-specific
idle tracking and standby exemptions for registered app stores in JobScheduler.
It also adds a centralized `RebootScheduler` alongside the shipping
`RebootReadinessManager` service in `packages/modules/Scheduling`, plus a periodic
cleanup job for Private Compute Core egress reminders.

### 30.8.1 DesktopIdlenessTracker for Desktop Devices

`IdleController.initIdleStateTracker()` (`IdleController.java:134-145`) now
instantiates `DesktopIdlenessTracker` when `Flags.desktopIdlenessTrackerEnabled()`
is true and the device advertises `PackageManager.FEATURE_PC`. In `r2`, the
`com.android.server.job.desktop_idleness_tracker_enabled` flag is enabled in
`trunk_staging`, with no `cp4a` override yet.

**Source path**: `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/idle/DesktopIdlenessTracker.java`

Unlike handheld `DeviceIdlenessTracker`, `DesktopIdlenessTracker` models
desktop and laptop hardware inputs when deciding whether the device is active
(`DesktopIdlenessTracker.java:517-537`):

- **Display and lid state**: an external display turned on keeps the device
  active even if the laptop lid closes (`DeviceStateManager` callback for
  `PROPERTY_LAPTOP_HARDWARE_CONFIGURATION_LID_CLOSED`).
- **Dock and dreaming**: `ACTION_DOCK_IDLE` and dreaming allow idle maintenance
  even while the screen remains on (`(mScreenOn && !mDreaming && !mDockIdle)`).
- **Media and projection**: active unmuted `USAGE_MEDIA` playback
  (`AudioPlaybackCallback`) or active automotive/system projection (`UiModeManager`)
  blocks idleness.
- **Battery and maintenance windows**: low battery blocks idleness, and when on
  battery (`plugged == 0`), idle state is reported only during Doze maintenance
  windows (`DesktopIdlenessTracker.java:547-595`).

To avoid continuous battery broadcasts, `DesktopIdlenessTracker` latches high
power delivery (`MIN_STABLE_WATTAGE_UW = 45_000_000`, or 45 W) in
`updateStablePowerState()` (`DesktopIdlenessTracker.java:386-398, 491-510`).
Once `mIsStablePower` latches, it stays true until physical power
disconnection (`plugged == 0`), even when a full battery reports
`NOT_CHARGING`. While screen-on or dreaming, it schedules inexact window alarms
(`setWindow()` with `mIdleWindowSlop`); while on battery outside maintenance
windows, it cancels idle alarms completely.

### 30.8.2 Registered App Stores and JobInfo.CATEGORY_APP_UPDATES

Android 17 QPR2 adds Registered App Stores support across PackageManager and
JobScheduler behind `android.permission.flags.registered_app_store` (enabled
`READ_ONLY` in `cp4a`). `JobInfo.Builder.setCategory()` accepts
`JobInfo.CATEGORY_APP_UPDATES` (`JobInfo.java:467, 1342-1348`). Update jobs
using this category cannot combine with `setPersisted(true)`,
`setPrefetch(true)`, or `setUserInitiated(true)` (`JobInfo.java:2538-2552`).

Two server-side checks enforce eligibility:

1. **Schedule-time permission check**: `JobSchedulerService` checks
   `Manifest.permission.INSTALL_PACKAGES_AS_REGISTERED_APP_STORE` when a job
   sets `CATEGORY_APP_UPDATES` and throws `SecurityException` otherwise
   (`JobSchedulerService.java:5123-5130`).
2. **Standby bucket exemption**: `JobStatus.getEffectiveStandbyBucket()` queries
   `PackageManagerInternal.isCompliantRegisteredAppStore()` for the job's source
   package and user (`JobStatus.java:1570-1587`). Compliant stores receive
   `EXEMPTED_INDEX`, bypassing App Standby Bucket throttling.

`JobStatus` also logs the job category to `SCHEDULED_JOB_STATE_CHANGED`
(`JobStatus.java:3032-3033`). Separately, `JobScheduler.getPendingJobForPackage()`
(`JobScheduler.java:540-547`) adds a `@TestApi` method guarded by `DUMP`
permission for inspecting another package's pending job.

### 30.8.3 RebootScheduler in the Scheduling Module

`packages/modules/Scheduling` (`com.android.scheduling` APEX) introduces
`RebootScheduler`, a centralized privileged service for coordinating unattended
and regular device reboots. It sits behind the
`com.android.scheduling.flags.enable_reboot_scheduler_implementation` flag
(`packages/modules/Scheduling/flags/exported-flags.aconfig:4-10`), which has no
`cp4a` or `trunk_staging` override in `r2` (off by default). Dialog-await
handling in `RebootEvaluationCoordinator` also remains a stub `TODO`
(`RebootEvaluationCoordinator.java:397-400`).

When enabled, `SchedulingFrameworkInitializer.registerServiceWrappers()`
registers `@SystemApi` `RebootSchedulerManager` under `"reboot_scheduler"`
(`RebootSchedulerManager.java:59-62`). It shares the `IRebootReadinessManager`
binder interface hosted by `RebootReadinessManagerService`
(`RebootReadinessManagerService.java:245-276`). Callers must hold
`Manifest.permission.REBOOT` and pass UID-to-package validation
(`RebootScheduler.java:444-482`).

`RebootSchedulerManager` provides four main operations:

- `scheduleReboot(RebootParams, String tag)` schedules or replaces a request
  scoped to the caller's package and `tag`. `RebootParams` specifies a mode
  (`REBOOT_MODE_IMMEDIATE_WHEN_READY` or `REBOOT_MODE_WITHIN_WINDOW`), a
  mechanism (`REBOOT_MECHANISM_RESUME_ON_REBOOT` or
  `REBOOT_MECHANISM_REGULAR_REBOOT`), optional delay, pre-reboot notification
  opt-in, and `RebootConditions`.
- `cancelReboot(String tag)` and `getScheduledReboot(String tag)` cancel or
  inspect a client's active request.
- `getUnifiedRebootWindow()` and `setUnifiedRebootWindow(RebootWindow)` manage
  the global maintenance window (defaulting to 02:00-04:00 local time).
  `RebootScheduler` picks a randomized evaluation time inside the window while
  reserving a 20-minute `REBOOT_PROCESS_MAX_DURATION_MILLIS` margin
  (`RebootScheduler.java:63-65, 504-516`).

#### RebootScheduler evaluation pipeline and precondition engine

```mermaid
flowchart TD
    MGR["RebootSchedulerManager<br/>(scheduleReboot / setUnifiedRebootWindow)"] -->|"Binder IPC"| RS["RebootScheduler<br/>(AlarmManager RTC_WAKEUP)"]
    RS --> STORE["RebootSchedulerDataStore<br/>(reboot_scheduler_state.pb)"]
    RS -->|"Window triggers"| COORD["RebootEvaluationCoordinator<br/>(WakeLock + State Machine)"]
    COORD --> LSKF["LskfPreparationMonitor<br/>(Resume on Reboot LSKF)"]
    COORD --> ENG["condition/Engine<br/>(Precondition Monitors)"]
    ENG --> MAND["Mandatory:<br/>DeviceNotInSosMode, DeviceNotInCall"]
    ENG --> URG["Urgency-Gated:<br/>NoAlarmInTenMinutes, DeviceIdle"]
    ENG --> CONF["Configurable:<br/>Charging, MinBattery, MinStorage, Network"]
    COORD -->|"Notify clients"| LIST["RebootSchedulerListenerService<br/>(onRebootPrepared)"]
    COORD -->|"SIM PIN replay + apply"| REBOOT["RecoverySystem.rebootAndApply()<br/>or PowerManager.reboot()"]

    style RS fill:#e1f5fe
    style COORD fill:#fff3e0
    style ENG fill:#e8f5e9
```

The precondition `Engine` (`condition/Engine.java:130-172, 295-348`) classifies
conditions into four evaluation tiers:

| Tier | Condition / Monitor | Urgency or Mechanism Behavior |
|------|---------------------|-------------------------------|
| Mandatory | `DeviceNotInSosModeCondition`, `DeviceNotInCallCondition` | Always required for every request |
| Urgency-gated | `NoAlarmInTenMinutesCondition`, `DeviceIdleCondition` | `CRITICAL` bypasses both; `SECURITY_SENSITIVE` bypasses `DeviceIdleCondition` |
| Configurable | `ChargingRequiredCondition`, `MinimumBatteryLevelMonitor`, `MinimumStorageSpaceMonitor` | Evaluated from `RebootRequestConditions` |
| Resume on Reboot | `NetworkAvailabilityCondition` | Required when `REBOOT_MECHANISM_RESUME_ON_REBOOT` is used |

During evaluation, `RebootEvaluationCoordinator` acquires a partial `WakeLock`,
verifies LSKF capture via `LskfPreparationMonitor`, and notifies opted-in
clients through `RebootSchedulerListenerService` (`onRebootPrepared()`). It
then calls `TelephonyManager.prepareForUnattendedReboot()` for SIM PIN replay
and triggers `RecoverySystem.rebootAndApply()` or `PowerManager.reboot()`.
`RebootSchedulerDataStore` persists requests and the unified window to
`reboot_scheduler_state.pb` in device-protected APEX storage, restoring pending
requests across soft reboots (`RebootScheduler.java:165-169`). Administrators
can exercise it via `adb shell cmd reboot_readiness` subcommands
(`schedule-reboot`, `cancel-reboot`, `get-scheduled-reboot`,
`get-unified-reboot-window`, `set-unified-reboot-window`).

### 30.8.4 RebootReadinessManager and RebootReadinessManagerService

While `RebootScheduler` (§30.8.3) stays flag-gated by default, `RebootReadinessManager`
and `RebootReadinessManagerService` ship active in `packages/modules/Scheduling`
(`SystemServer.java:3030-3033`). `SchedulingFrameworkInitializer.registerServiceWrappers()`
registers `@SystemApi` `RebootReadinessManager` under `Context.REBOOT_READINESS_SERVICE`
(`"reboot_readiness"`, `SchedulingFrameworkInitializer.java:38-43`).

`RebootReadinessManagerService` hosts the `IRebootReadinessManager` binder
interface (`IRebootReadinessManager.aidl:31-38`). Privileged updaters holding
`Manifest.permission.REBOOT` call `markRebootPending()`, `cancelPendingReboot()`,
and `isReadyToReboot()` (`RebootReadinessManager.java:255-290`). When readiness
changes, the service sends `RebootReadinessManager.ACTION_REBOOT_READY` with
`EXTRA_IS_READY_TO_REBOOT` (`RebootReadinessManagerService.java:561-608`).

Once a client calls `markRebootPending()`, `pollRebootReadinessState()` polls
every `mActivePollingIntervalMs` (default 5 minutes) via `AlarmManager.setExact()`
(`RebootReadinessManagerService.java:113-114, 431-445`). `getRebootReadinessLocked()`
requires three conditions (`RebootReadinessManagerService.java:448-466`):

- **Interactivity threshold (`checkDeviceInteractivity()`)**: The service tracks
  `ACTION_SCREEN_ON`, `ACTION_SCREEN_OFF`, and `PowerManager.isInteractive()`
  (`RebootReadinessManagerService.java:214-232, 636-648`). Elapsed non-interactive
  time must exceed `mInteractivityThresholdMs` (default 30 minutes, `lines 115, 527-532`).
- **Registered subsystem callbacks (`checkSystemComponentsState()`)**: Subsystems
  holding `Manifest.permission.SIGNAL_REBOOT_READINESS` register
  `RequestRebootReadinessStatusListener` callbacks via
  `addRequestRebootReadinessStatusListener()` (`RebootReadinessManager.java:298-310`).
  During checks, `IRequestRebootReadinessStatusListener.onRequestRebootReadinessStatus()`
  polls each callback with a 1-minute timeout for `RebootReadinessStatus`
  (`RebootReadinessManagerService.java:484-523`). The check also blocks on active
  tethered clients or an `AlarmManager.getNextAlarmClock()` trigger within
  `mAlarmClockThresholdMs` (default 10 minutes, `lines 470-482`).
- **Active app and foreground tracking (`checkBackgroundAppActivity()`)**: The
  service queries `ActivityManager.getRunningServices(Integer.MAX_VALUE)` and blocks
  reboot while any running service reports `RunningServiceInfo.foreground`
  (`RebootReadinessManagerService.java:539-559`).

`RebootReadinessManagerService` gates `ACTION_REBOOT_READY` on these signals. OTA
clients and unattended Resume-on-Reboot flows (see Chapter 55, Section 55.10, and
`RecoverySystem.prepareForUnattendedUpdate()` / `rebootAndApply()`) wait for
this signal before triggering a reboot. `RebootReadinessLogger` writes readiness metrics to
`reboot-readiness/reboot-stats.xml` in device-protected APEX storage and emits
`UNATTENDED_REBOOT_OCCURRED` after the first unlock (`ACTION_USER_PRESENT`,
`RebootReadinessLogger.java:55, 104-108, 217-244`). Administrators can exercise
these checks via `adb shell cmd reboot_readiness` subcommands (`start-readiness-checks`,
`check-interactivity-state`, `check-subsystems-state`, `check-app-activity-state`,
`RebootReadinessShellCommand.java:74-86`).

### 30.8.5 PccEgressPeriodicService and Other QPR2 Scheduler Changes

Private Compute Core (PCC) adds `PccEgressPeriodicService`
(`frameworks/base/services/core/java/com/android/server/privatecompute/PccEgressPeriodicService.java:30-54`),
a `JobService` scheduled when `Flags.enablePccAssistantEgress()` is enabled
(enabled in `cp4a`). `PccSandboxManagerServiceImpl.scheduleCleanupJob()`
(`PccSandboxManagerServiceImpl.java:2266-2296`) schedules job ID `1` under the
`"com.android.server.privatecompute.egress_validation"` namespace with a
12-hour period, `setRequiresCharging(true)`, and `setRequiresDeviceIdle(true)`.
Each run calls `PccSandboxManagerInternal.onPeriodicCleanupJob()` to prune
stale validation data. It also triggers `EgressReminderHandler.evaluateReminders()`
against the `pcc_egress_reminders` SQLite table
(`EgressReminderDatabaseHandler.java:39`), marking 180-day reminders pending
for delivery upon device unlock.

Several smaller scheduler changes also land in `r2`:

- **Flexibility presets**: `FlexibilityController` adds `flex_everything`,
  `flex_charging_oriented`, and `flex_preferred_connectivity_oriented` flags
  (`FlexibilityController.java:143-155`).
- **Pending reason ordering**: `prioritize_active_restrictions_over_soft_constraints`
  places active restrictions such as thermal throttling ahead of soft
  constraints in `JobStatus.getPendingJobReasons()` (`JobStatus.java:2650-2655`).
- **TV concurrency & store I/O**: `allow_concurrency_limit_to_one_on_tv` (enabled
  in `cp4a`) lowers the TV concurrency floor to `1` (`JobConcurrencyManager.java:2074`).
  `use_shared_appscheduling_io_thread` moves `JobStore` disk I/O to a shared
  thread (`JobStore.java:231`), and `remove_proto_dumpsys` retires
  `dumpsys jobscheduler --proto` (`JobSchedulerService.java:6199`).
- **Scaffolded / Doze flags**: `enable_charging_job_quotas` is declared in
  `service/aconfig/job.aconfig:112-116` with no runtime callers yet. In
  `device_idle.aconfig`, `stop_power_save_temp_whitelist_broadcast` (enabled in
  `cp4a`) suppresses the `power_save_temp_whitelist` broadcast.

### 30.8.6 UsageStats Duration Queries and Caller Verification

Android 17 QPR2 adds structured duration queries and tighter caller verification
in `UsageStats`:

- **App usage duration queries**: `AppUsageDurationQuery.aidl`
  (`frameworks/base/core/java/android/app/usage/AppUsageDurationQuery.aidl:19`)
  declares the `AppUsageDurationQuery` parcelable for
  `IUsageStatsManager.queryAppUsageDuration()`
  (`IUsageStatsManager.aidl:100`). Callers holding
  `Manifest.permission.QUERY_APP_USAGE` invoke
  `UsageStatsManager.queryAppUsageDuration()` (`UsageStatsManager.java:1698-1716`).
  The `android.app.supervision.flags.enable_supervision_package_usage_apis`
  flag (`ENABLED` and `READ_ONLY` in `cp4a`) gates this API. `AppUsageDurationQuery.Builder`
  (`AppUsageDurationQuery.java:160-232`) validates `[startTimeMillis, endTimeMillis)`
  and accepts daily, weekly, monthly, or yearly intervals.
  `UserUsageStatsService.queryAppUsageDuration()`
  (`UserUsageStatsService.java:1392-1420`) clamps the start time to the past
  `MAX_QUERY_AGE_DAYS` days (30 days per `AppUsageDurationQuery.java:36`).
- **Caller check on usage reporting**: `UsageStatsService` calls
  `checkCallerIsSameApp(callingPackage)` in `reportPastUsageStart()`
  (`UsageStatsService.java:3605-3607`) and `reportUsageStop()`
  (`UsageStatsService.java:3638-3640`). The flag
  `android.app.usage.enforce_caller_check_on_usage_reporting`
  (`frameworks/base/core/java/android/app/usage/flags.aconfig:45-52`, `ENABLED`
  and `READ_ONLY` in `cp4a`) gates both checks. `checkCallerIsSameApp()`
  (`UsageStatsService.java:2781-2795`) resolves `callingPackage` via
  `PackageManagerInternal.getPackageUid()` and throws `SecurityException` unless
  `isCallerFromSameUserAndApp()` succeeds.

---

## 30.9 Try It

This section provides hands-on exercises to explore Android's background task
scheduling infrastructure.

### 30.9.1 Exercise: Inspect JobScheduler State

```bash
# Dump all scheduled jobs
adb shell dumpsys jobscheduler

# The output includes:
# - Registered jobs (per-app, with constraints)
# - Currently running jobs
# - Pending job queue
# - Controller states
# - Quota usage per standby bucket
# - Recent execution history

# Look at registered jobs for a specific package
adb shell dumpsys jobscheduler | grep -B 2 -A 20 "com.google.android.gms"

# Check standby buckets for all apps
adb shell dumpsys usagestats | grep -A 2 "bucket"

# View job execution timeline
adb shell dumpsys jobscheduler | grep -A 20 "Recently completed jobs"
```

### 30.9.2 Exercise: Schedule and Monitor a Job

Create a simple job:

```java
public class DemoJobService extends JobService {
    private static final String TAG = "DemoJob";

    @Override
    public boolean onStartJob(JobParameters params) {
        Log.d(TAG, "Job started: id=" + params.getJobId()
            + " network=" + params.getNetwork());

        // Simulate async work
        new Thread(() -> {
            try {
                Thread.sleep(5000); // 5 seconds of work
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
            Log.d(TAG, "Job completed: id=" + params.getJobId());
            jobFinished(params, false);
        }).start();

        return true;
    }

    @Override
    public boolean onStopJob(JobParameters params) {
        Log.d(TAG, "Job stopped: id=" + params.getJobId()
            + " reason=" + params.getStopReason());
        return true; // Reschedule
    }
}
```

Schedule it:

```java
ComponentName service = new ComponentName(this, DemoJobService.class);

JobInfo.Builder builder = new JobInfo.Builder(1001, service)
    .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
    .setRequiresCharging(false)
    .setMinimumLatency(5000)      // 5 seconds minimum delay
    .setOverrideDeadline(30000);  // 30 seconds maximum delay

JobScheduler scheduler = getSystemService(JobScheduler.class);
int result = scheduler.schedule(builder.build());
Log.d("Schedule", "Result: " + (result == JobScheduler.RESULT_SUCCESS
    ? "SUCCESS" : "FAILURE"));
```

Force-run it from adb:

```bash
# Force run the job immediately (bypass constraints)
adb shell cmd jobscheduler run -f com.example.myapp 1001

# Watch logcat for the job output
adb logcat -s DemoJob:D

# Check the job's current state
adb shell dumpsys jobscheduler | grep -A 15 "com.example.myapp"
```

### 30.9.3 Exercise: Test Alarm Scheduling

```java
public class AlarmDemoActivity extends Activity {

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        AlarmManager am = getSystemService(AlarmManager.class);

        // 1. Inexact alarm (batched by system)
        PendingIntent inexactPi = PendingIntent.getBroadcast(this, 0,
            new Intent(this, AlarmReceiver.class).setAction("INEXACT"),
            PendingIntent.FLAG_IMMUTABLE);
        am.set(AlarmManager.ELAPSED_REALTIME_WAKEUP,
            SystemClock.elapsedRealtime() + 60_000, inexactPi);

        // 2. Exact alarm (requires SCHEDULE_EXACT_ALARM on API 31+)
        if (am.canScheduleExactAlarms()) {
            PendingIntent exactPi = PendingIntent.getBroadcast(this, 1,
                new Intent(this, AlarmReceiver.class).setAction("EXACT"),
                PendingIntent.FLAG_IMMUTABLE);
            am.setExact(AlarmManager.RTC_WAKEUP,
                System.currentTimeMillis() + 30_000, exactPi);
        }

        // 3. Alarm clock (always fires on time, shows in status bar)
        PendingIntent clockPi = PendingIntent.getActivity(this, 2,
            new Intent(this, AlarmDemoActivity.class),
            PendingIntent.FLAG_IMMUTABLE);
        PendingIntent alarmPi = PendingIntent.getBroadcast(this, 3,
            new Intent(this, AlarmReceiver.class).setAction("ALARM_CLOCK"),
            PendingIntent.FLAG_IMMUTABLE);
        am.setAlarmClock(
            new AlarmManager.AlarmClockInfo(
                System.currentTimeMillis() + 120_000, clockPi),
            alarmPi);

        Log.d("AlarmDemo", "Alarms scheduled");
    }
}
```

Monitor from adb:

```bash
# View all pending alarms
adb shell dumpsys alarm | head -100

# View alarms for your package
adb shell dumpsys alarm | grep -A 5 "com.example.myapp"

# View alarm statistics
adb shell dumpsys alarm | grep -A 30 "Alarm Stats"

# View alarm clock (shown to user)
adb shell dumpsys alarm | grep "AlarmClock"
```

### 30.9.4 Exercise: WorkManager Chain

```java
// Step 1: Create workers
public class DownloadWorker extends Worker {
    @Override public Result doWork() {
        String url = getInputData().getString("url");
        Log.d("WM", "Downloading: " + url);
        // Simulate download
        try { Thread.sleep(2000); } catch (Exception e) {}
        return Result.success(new Data.Builder()
            .putString("local_path", "/data/downloaded_file")
            .build());
    }
}

public class ProcessWorker extends Worker {
    @Override public Result doWork() {
        String path = getInputData().getString("local_path");
        Log.d("WM", "Processing: " + path);
        try { Thread.sleep(3000); } catch (Exception e) {}
        return Result.success(new Data.Builder()
            .putString("processed_path", "/data/processed_file")
            .build());
    }
}

public class UploadWorker extends Worker {
    @Override public Result doWork() {
        String path = getInputData().getString("processed_path");
        Log.d("WM", "Uploading: " + path);
        try { Thread.sleep(2000); } catch (Exception e) {}
        return Result.success();
    }
}

// Step 2: Build and enqueue the chain
OneTimeWorkRequest download = new OneTimeWorkRequest.Builder(DownloadWorker.class)
    .setInputData(new Data.Builder().putString("url", "https://example.com/data").build())
    .addTag("pipeline")
    .build();

OneTimeWorkRequest process = new OneTimeWorkRequest.Builder(ProcessWorker.class)
    .addTag("pipeline")
    .build();

OneTimeWorkRequest upload = new OneTimeWorkRequest.Builder(UploadWorker.class)
    .setConstraints(new Constraints.Builder()
        .setRequiredNetworkType(NetworkType.CONNECTED)
        .build())
    .addTag("pipeline")
    .build();

WorkManager.getInstance(context)
    .beginWith(download)
    .then(process)
    .then(upload)
    .enqueue();

// Step 3: Observe the chain
WorkManager.getInstance(context)
    .getWorkInfosByTagLiveData("pipeline")
    .observe(this, workInfos -> {
        for (WorkInfo info : workInfos) {
            Log.d("WM", "Work " + info.getId()
                + " state=" + info.getState()
                + " progress=" + info.getProgress());
        }
    });
```

### 30.9.5 Exercise: Test Doze Mode

```bash
# Re-enable device idle mode (if previously disabled); the force-idle
# commands below are what actually put the device into Doze
adb shell dumpsys deviceidle enable

# Force device into light Doze
adb shell dumpsys deviceidle force-idle light

# Force device into deep Doze
adb shell dumpsys deviceidle force-idle deep

# Check Doze state
adb shell dumpsys deviceidle get deep
adb shell dumpsys deviceidle get light

# Step through Doze states
adb shell dumpsys deviceidle step light
adb shell dumpsys deviceidle step deep

# Observe: your scheduled jobs and alarms will be deferred

# Exit Doze
adb shell dumpsys deviceidle unforce
adb shell dumpsys deviceidle disable

# Check which apps are whitelisted from Doze
adb shell dumpsys deviceidle whitelist
```

### 30.9.6 Exercise: Test App Standby Buckets

```bash
# Check current bucket for an app
adb shell am get-standby-bucket com.example.myapp

# Set bucket for testing
adb shell am set-standby-bucket com.example.myapp active
adb shell am set-standby-bucket com.example.myapp working_set
adb shell am set-standby-bucket com.example.myapp frequent
adb shell am set-standby-bucket com.example.myapp rare
adb shell am set-standby-bucket com.example.myapp restricted

# Observe the effect on your scheduled jobs
adb shell dumpsys jobscheduler | grep -A 10 "com.example.myapp"

# Restore automatic bucket assignment: set the bucket back to active;
# the system then re-ages it based on real usage (there is no dedicated
# reset command -- only set-standby-bucket and get-standby-bucket exist)
adb shell am set-standby-bucket com.example.myapp active
```

### 30.9.7 Exercise: Test Background Restrictions

```bash
# Restrict background for an app (simulates Battery Saver per-app restriction)
adb shell cmd appops set com.example.myapp RUN_IN_BACKGROUND deny
adb shell cmd appops set com.example.myapp RUN_ANY_IN_BACKGROUND deny

# Observe: background services will be stopped, jobs deferred

# Reset
adb shell cmd appops set com.example.myapp RUN_IN_BACKGROUND allow
adb shell cmd appops set com.example.myapp RUN_ANY_IN_BACKGROUND allow

# Simulate Battery Saver mode
adb shell settings put global low_power 1

# Observe the effect on pending jobs
adb shell dumpsys jobscheduler | grep "Ready"

# Disable Battery Saver
adb shell settings put global low_power 0
```

### 30.9.8 Exercise: Foreground Service with Type

```java
public class LocationTrackingService extends Service {
    private static final int NOTIFICATION_ID = 100;
    private LocationManager locationManager;
    private LocationListener locationListener;

    @Override
    public void onCreate() {
        super.onCreate();
        locationManager = getSystemService(LocationManager.class);
        locationListener = location -> {
            Log.d("LocationFGS", "Location: " + location.getLatitude()
                + ", " + location.getLongitude());
        };
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        Notification notification = new NotificationCompat.Builder(
                this, "location_channel")
            .setContentTitle("Tracking Location")
            .setContentText("Your location is being tracked")
            .setSmallIcon(R.drawable.ic_location)
            .setOngoing(true)
            .build();

        // Specify the foreground service type
        startForeground(NOTIFICATION_ID, notification,
            ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION);

        // Now we can request location updates in the background
        locationManager.requestLocationUpdates(
            LocationManager.GPS_PROVIDER, 5000, 10, locationListener);

        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        locationManager.removeUpdates(locationListener);
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
```

Required manifest entries:

```xml
<uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
<uses-permission android:name="android.permission.FOREGROUND_SERVICE_LOCATION" />
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" />

<service
    android:name=".LocationTrackingService"
    android:foregroundServiceType="location"
    android:exported="false" />
```

Monitor foreground services:

```bash
# List running foreground services
adb shell dumpsys activity services | grep "isForeground=true"

# Detailed service info
adb shell dumpsys activity services com.example.myapp

# Check foreground service types in use (the FGS type bitmask is printed
# as types=0x... on the same line as isForeground=)
adb shell dumpsys activity services | grep "types=0x"
```

### 30.9.9 Exercise: Observe Broadcast Restrictions

```java
// This manifest receiver will NOT work on API 26+ for most implicit broadcasts
// <receiver android:name=".ConnectivityReceiver">
//     <intent-filter>
//         <action android:name="android.net.conn.CONNECTIVITY_CHANGE" />
//     </intent-filter>
// </receiver>

// Instead, register at runtime:
public class MainActivity extends Activity {
    private BroadcastReceiver connectivityReceiver;

    @Override
    protected void onResume() {
        super.onResume();
        connectivityReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                Log.d("Broadcast", "Network changed: " + intent.getAction());
            }
        };
        registerReceiver(connectivityReceiver,
            new IntentFilter(ConnectivityManager.CONNECTIVITY_ACTION));
    }

    @Override
    protected void onPause() {
        super.onPause();
        if (connectivityReceiver != null) {
            unregisterReceiver(connectivityReceiver);
            connectivityReceiver = null;
        }
    }
}

// Or better yet, use the modern approach:
ConnectivityManager cm = getSystemService(ConnectivityManager.class);
cm.registerDefaultNetworkCallback(new ConnectivityManager.NetworkCallback() {
    @Override
    public void onAvailable(Network network) {
        Log.d("Network", "Connected: " + network);
    }

    @Override
    public void onLost(Network network) {
        Log.d("Network", "Disconnected: " + network);
    }
});
```

### 30.9.10 Exercise: Build a Complete Background Task Solution

Combine all the concepts into a robust background sync solution:

```java
// 1. Define the worker
public class DataSyncWorker extends CoroutineWorker {

    @Override
    public ForegroundInfo getForegroundInfo() {
        return createForegroundInfo("Syncing data...");
    }

    @Override
    public Result doWork() {
        // Report progress
        setProgress(new Data.Builder()
            .putInt("progress", 0)
            .build());

        try {
            // Step 1: Download updates
            List<Update> updates = downloadUpdates();
            setProgress(new Data.Builder().putInt("progress", 33).build());

            // Step 2: Apply updates locally
            applyUpdates(updates);
            setProgress(new Data.Builder().putInt("progress", 66).build());

            // Step 3: Upload local changes
            uploadChanges();
            setProgress(new Data.Builder().putInt("progress", 100).build());

            return Result.success();
        } catch (IOException e) {
            Log.e("Sync", "Sync failed", e);
            if (getRunAttemptCount() < 3) {
                return Result.retry();
            } else {
                return Result.failure(new Data.Builder()
                    .putString("error", e.getMessage())
                    .build());
            }
        }
    }
}

// 2. Schedule periodic sync
public class SyncScheduler {
    public static void schedulePeriodicSync(Context context) {
        Constraints constraints = new Constraints.Builder()
            .setRequiredNetworkType(NetworkType.CONNECTED)
            .setRequiresBatteryNotLow(true)
            .build();

        PeriodicWorkRequest syncRequest =
            new PeriodicWorkRequest.Builder(
                DataSyncWorker.class,
                1, TimeUnit.HOURS,          // Repeat every hour
                15, TimeUnit.MINUTES)       // Flex window: 15 min
            .setConstraints(constraints)
            .setBackoffCriteria(
                BackoffPolicy.EXPONENTIAL,
                WorkRequest.MIN_BACKOFF_MILLIS,
                TimeUnit.MILLISECONDS)
            .addTag("periodic-sync")
            .build();

        WorkManager.getInstance(context).enqueueUniquePeriodicWork(
            "data-sync",
            ExistingPeriodicWorkPolicy.KEEP,
            syncRequest);
    }

    // One-time immediate sync (user-initiated)
    public static void syncNow(Context context) {
        OneTimeWorkRequest syncRequest =
            new OneTimeWorkRequest.Builder(DataSyncWorker.class)
            .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
            .setConstraints(new Constraints.Builder()
                .setRequiredNetworkType(NetworkType.CONNECTED)
                .build())
            .addTag("immediate-sync")
            .build();

        WorkManager.getInstance(context).enqueueUniqueWork(
            "immediate-sync",
            ExistingWorkPolicy.REPLACE,
            syncRequest);
    }
}

// 3. Observe sync status in UI
public class SyncStatusFragment extends Fragment {
    @Override
    public void onViewCreated(View view, Bundle savedInstanceState) {
        WorkManager.getInstance(requireContext())
            .getWorkInfosForUniqueWorkLiveData("data-sync")
            .observe(getViewLifecycleOwner(), workInfos -> {
                if (workInfos == null || workInfos.isEmpty()) return;
                WorkInfo info = workInfos.get(0);

                switch (info.getState()) {
                    case RUNNING:
                        int progress = info.getProgress().getInt("progress", 0);
                        showProgress(progress);
                        break;
                    case SUCCEEDED:
                        showSuccess();
                        break;
                    case FAILED:
                        String error = info.getOutputData().getString("error");
                        showError(error);
                        break;
                    case ENQUEUED:
                        showWaiting();
                        break;
                }
            });
    }
}
```

---

## 30.10 Summary

### 30.10.1 Choosing the Right API

```mermaid
flowchart TD
    A["I need to do<br/>background work"] --> B{"Is it time-critical<br/>and user-facing?"}
    B -->|"Yes (alarm clock,<br/>calendar reminder)"| C["AlarmManager<br/>setAlarmClock()"]

    B -->|No| D{"Must it run at<br/>a specific time?"}
    D -->|Yes| E["AlarmManager<br/>setExact()"]

    D -->|No| F{"Is it deferrable<br/>and constraint-dependent?"}
    F -->|Yes| G{Using AndroidX?}
    G -->|Yes| H["WorkManager<br/>(recommended)"]
    G -->|No| I["JobScheduler<br/>(direct)"]

    F -->|No| J{"Is the user<br/>actively aware?"}
    J -->|"Yes (music, nav,<br/>call, upload)"| K["Foreground Service<br/>with notification"]

    J -->|No| L{"Is it brief<br/>(< 10 min)?"}
    L -->|Yes| H
    L -->|No| M["Foreground Service<br/>or split into<br/>shorter work units"]

    style H fill:#c8e6c9
    style C fill:#fff9c4
    style K fill:#bbdefb
```

**Key takeaways from this chapter:**

1. **Background limits are pervasive**: Since Android 8.0, apps cannot
   freely run background services. Every version since has added further
   restrictions. Apps must design around these limits from the start.

2. **JobScheduler is the platform primitive**: All constraint-based background
   work should go through JobScheduler (directly or via WorkManager). The
   controller architecture with its 12+ StateControllers provides a flexible,
   extensible constraint evaluation system.

3. **AlarmManager is for time-specific work only**: Use it for alarm clocks,
   calendar reminders, and other user-facing timed events. Exact alarm
   permissions restrict access to prevent abuse.

4. **WorkManager is the recommended abstraction**: For AndroidX apps,
   WorkManager provides persistence, chaining, observability, and backward
   compatibility on top of JobScheduler and AlarmManager.

5. **Foreground services require types and notifications**: Modern Android
   enforces typed foreground services with corresponding permissions. The
   notification serves as both user information and accountability.

6. **Broadcast restrictions prevent wake-up storms**: Manifest-registered
   receivers for implicit broadcasts are mostly blocked. Apps must use
   context-registered receivers, JobScheduler content triggers, or
   ConnectivityManager callbacks instead.

7. **Standby buckets tier everything**: An app's background execution budget
   depends on its standby bucket, which reflects user engagement. Active apps
   get more budget; rarely-used apps are heavily restricted. Eligible registered
   app stores can exempt update jobs via `JobInfo.CATEGORY_APP_UPDATES`.

8. **Centralized reboot scheduling and readiness**: `RebootScheduler` in
   `packages/modules/Scheduling` adds a flag-gated privileged coordinator for
   Resume on Reboot and regular reboots with pluggable precondition monitors.
   Alongside it, `RebootReadinessManager` and `RebootReadinessManagerService`
   ship active to gate unattended reboots on device inactivity, subsystem
   callbacks, and foreground service checks.

---

## Key Source Files Reference

| Component | Source Path |
|-----------|------------|
| JobSchedulerService | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/JobSchedulerService.java` |
| JobStore | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/JobStore.java` |
| JobConcurrencyManager | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/JobConcurrencyManager.java` |
| JobServiceContext | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/JobServiceContext.java` |
| StateController (base) | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/StateController.java` |
| JobStatus | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/JobStatus.java` |
| ConnectivityController | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/ConnectivityController.java` |
| TimeController | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/TimeController.java` |
| QuotaController | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/QuotaController.java` |
| FlexibilityController | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/FlexibilityController.java` |
| BatteryController | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/BatteryController.java` |
| IdleController | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/IdleController.java` |
| DesktopIdlenessTracker | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/idle/DesktopIdlenessTracker.java` |
| BackgroundJobsController | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/BackgroundJobsController.java` |
| DeviceIdleJobsController | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/DeviceIdleJobsController.java` |
| ContentObserverController | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/ContentObserverController.java` |
| ThermalStatusRestriction | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/restrictions/ThermalStatusRestriction.java` |
| PrefetchController | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/PrefetchController.java` |
| RestrictingController | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/controllers/RestrictingController.java` |
| JobNotificationCoordinator | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/JobNotificationCoordinator.java` |
| JobPerfettoTracer | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/JobPerfettoTracer.java` |
| AlarmManagerService | `frameworks/base/apex/jobscheduler/service/java/com/android/server/alarm/AlarmManagerService.java` |
| UserWakeupStore | `frameworks/base/apex/jobscheduler/service/java/com/android/server/alarm/UserWakeupStore.java` |
| JobScheduler (public API) | `frameworks/base/apex/jobscheduler/framework/java/android/app/job/JobScheduler.java` |
| Scheduler aconfig flags | `frameworks/base/apex/jobscheduler/framework/aconfig/`, `frameworks/base/apex/jobscheduler/service/aconfig/` |
| JobSchedulerInternal | `frameworks/base/apex/jobscheduler/framework/java/com/android/server/job/JobSchedulerInternal.java` |
| RebootReadinessManager | `packages/modules/Scheduling/framework/java/android/scheduling/RebootReadinessManager.java` |
| IRebootReadinessManager | `packages/modules/Scheduling/framework/aidl/android/scheduling/IRebootReadinessManager.aidl` |
| RebootReadinessManagerService | `packages/modules/Scheduling/service/java/com/android/server/scheduling/RebootReadinessManagerService.java` |
| RebootReadinessLogger | `packages/modules/Scheduling/service/java/com/android/server/scheduling/RebootReadinessLogger.java` |
| RebootSchedulerManager | `packages/modules/Scheduling/framework/java/android/scheduling/RebootSchedulerManager.java` |
| RebootScheduler | `packages/modules/Scheduling/service/java/com/android/server/scheduling/rebootscheduler/RebootScheduler.java` |
| RebootEvaluationCoordinator | `packages/modules/Scheduling/service/java/com/android/server/scheduling/rebootscheduler/RebootEvaluationCoordinator.java` |
| Reboot Condition Engine | `packages/modules/Scheduling/service/java/com/android/server/scheduling/rebootscheduler/condition/Engine.java` |
| RebootSchedulerDataStore | `packages/modules/Scheduling/service/java/com/android/server/scheduling/rebootscheduler/RebootSchedulerDataStore.java` |
| PccEgressPeriodicService | `frameworks/base/services/core/java/com/android/server/privatecompute/PccEgressPeriodicService.java` |
| AppUsageDurationQuery AIDL | `frameworks/base/core/java/android/app/usage/AppUsageDurationQuery.aidl` |
| UsageStatsService | `frameworks/base/services/usage/java/com/android/server/usage/UsageStatsService.java` |
| UsageStats aconfig flags | `frameworks/base/core/java/android/app/usage/flags.aconfig` |
