# Chapter 28: Notification System

The Android notification system is one of the platform's most complex subsystems.
A single `notify()` call from an application triggers a cascade of steps. These are
permission checks, channel lookups, signal extraction, ranking, Do Not Disturb
filtering, listener dispatch, and finally UI rendering inside SystemUI. In Android 17 the core
service `NotificationManagerService.java` is one of the largest classes in the
framework and coordinates with over 70 helper classes.

This chapter traces the full
lifecycle of a notification. It starts at the public API and goes down through the
server-side pipeline, ranking engine, and attention effects. It ends in the SystemUI
shade.

Then the chapter covers the notification surfaces added in Android 17 and QPR2
(SDK `37.2` / `CINNAMON_BUN_2`). Android 17 introduces rich ongoing notifications,
system-managed notification rules, contextual modes, polite notifications, and AI
summarization. QPR2 adds direct ashmem scaling, hardware-decoded URI icons,
tri-state status bar icons, Notification Intelligence settings, and centralized
modes management.

---

## 28.1 Notification Architecture

### 28.1.1 High-Level Overview

Android's notification subsystem spans four distinct layers:

```
Applications
    |
    v
NotificationManager (android.app.NotificationManager)      <-- public SDK API
    |  (Binder IPC)
    v
NotificationManagerService (system_server)                  <-- policy engine
    |
    +---> RankingHelper           (signal extraction & sort)
    +---> PreferencesHelper       (channels, groups, per-app prefs)
    +---> ZenModeHelper / ContextualModeManagerService (Do Not Disturb & modes)
    +---> NotificationAttentionHelper  (sound, vibration, LED)
    +---> GroupHelper             (auto-grouping)
    +---> SnoozeHelper            (timed snooze)
    +---> ShortcutHelper          (conversation shortcuts)
    +---> NotificationListeners   (listener dispatch)
    +---> NotificationAssistants  (NAS adjustments)
    |
    v
SystemUI (notification shade, heads-up, bubbles, status bar icons)
```

The Binder interface that connects apps to the service is defined as
`INotificationManager.aidl`. Every `notify()` and `cancel()` call from
`NotificationManager` crosses the Binder into `system_server` where
`NotificationManagerService` runs.

Source files:

| Component | Path |
|-----------|------|
| `NotificationManager` | `frameworks/base/core/java/android/app/NotificationManager.java` |
| `INotificationManager` | `frameworks/base/core/java/android/app/INotificationManager.aidl` |
| `NotificationManagerService` | `frameworks/base/services/core/java/com/android/server/notification/NotificationManagerService.java` |
| `Notification` | `frameworks/base/core/java/android/app/Notification.java` |
| `NotificationChannel` | `frameworks/base/core/java/android/app/NotificationChannel.java` |
| `StatusBarNotification` | `frameworks/base/core/java/android/service/notification/StatusBarNotification.java` |

### 28.1.2 The Notification Object

A `Notification` object is the core data structure. It carries:

- **Small icon** (mandatory) -- displayed in the status bar and the shade header.
- **Content title and text** -- the primary textual content.
- **Channel ID** (mandatory since API 26) -- the channel that governs behavior.
- **PendingIntent** -- the tap action (`contentIntent`) and optionally a `deleteIntent`.
- **Actions** -- up to three buttons (including inline reply).
- **Style** -- one of `BigTextStyle`, `BigPictureStyle`, `InboxStyle`, `MessagingStyle`,
  `MediaStyle`, `CallStyle`, `DecoratedCustomViewStyle`, or `DecoratedMediaCustomViewStyle`.
- **Extras** -- a `Bundle` for arbitrary key-value pairs.
- **BubbleMetadata** -- optional metadata for bubble presentation.
- **Flags** -- bit flags like `FLAG_FOREGROUND_SERVICE`, `FLAG_AUTO_CANCEL`,
  `FLAG_GROUP_SUMMARY`, `FLAG_BUBBLE`, `FLAG_ONGOING_EVENT`, `FLAG_NO_CLEAR`.

### 28.1.3 Key Constants and Limits

From `NotificationManagerService`:

```java
// frameworks/base/services/core/java/com/android/server/notification/
//   NotificationManagerService.java (lines 508-509)
static final int MAX_PACKAGE_NOTIFICATIONS = 50;
static final float DEFAULT_MAX_NOTIFICATION_ENQUEUE_RATE = 5f;
```

A single package may have at most 50 active notifications. The enqueue rate is
limited to 5 notifications per second to prevent flooding.

Additional limits enforced by `PreferencesHelper`:

```java
// frameworks/base/services/core/java/com/android/server/notification/
//   PreferencesHelper.java (lines 138-140)
static final int NOTIFICATION_CHANNEL_COUNT_LIMIT = 5000;
static final int NOTIFICATION_CHANNEL_GROUP_COUNT_LIMIT = 6000;
```

### 28.1.4 Architecture Diagram

```mermaid
graph TB
    subgraph "Application Process"
        APP[App Code]
        NM[NotificationManager]
    end

    subgraph "system_server"
        NMS[NotificationManagerService]
        RH[RankingHelper]
        PH[PreferencesHelper]
        ZMH[ZenModeHelper]
        NAH[NotificationAttentionHelper]
        GH[GroupHelper]
        SH[SnoozeHelper]
        NL[NotificationListeners]
        NA[NotificationAssistants]
    end

    subgraph "SystemUI Process"
        SHADE[Notification Shade]
        HU[Heads-Up Display]
        BUBBLES[Bubble Controller]
        SBI[Status Bar Icons]
    end

    APP -->|"notify()"| NM
    NM -->|"Binder IPC"| NMS
    NMS --> RH
    NMS --> PH
    NMS --> ZMH
    NMS --> NAH
    NMS --> GH
    NMS --> SH
    NMS --> NL
    NMS --> NA
    NL -->|"onNotificationPosted()"| SHADE
    NL -->|"onNotificationPosted()"| HU
    NL -->|"onNotificationPosted()"| BUBBLES
    NL -->|"onNotificationPosted()"| SBI
```

### 28.1.5 Threading Model

`NotificationManagerService` uses a dedicated worker thread for most operations.
The Binder calls from apps arrive on the Binder thread pool, but the actual
processing is posted to a handler thread:

```java
// NotificationManagerService.java (lines 515-521)
// message codes
static final int MESSAGE_DURATION_REACHED = 2;
static final int MESSAGE_SEND_RANKING_UPDATE = 4;
static final int MESSAGE_LISTENER_HINTS_CHANGED = 5;
static final int MESSAGE_LISTENER_NOTIFICATION_FILTER_CHANGED = 6;
static final int MESSAGE_FINISH_TOKEN_TIMEOUT = 7;
static final int MESSAGE_ON_PACKAGE_CHANGED = 8;
```

There is also a separate ranking thread:

```java
// NotificationManagerService.java (lines 526-527)
// ranking thread messages
private static final int MESSAGE_RECONSIDER_RANKING = 1000;
private static final int MESSAGE_RANKING_SORT = 1001;
```

The critical synchronization primitive is `mNotificationLock`:

```java
// All reads/writes to mNotificationList, mNotificationsByKey, mSummaryByGroupKey,
// and mEnqueuedNotifications must hold mNotificationLock.
```

### 28.1.6 Signal Extractor Pipeline

The ranking pipeline is driven by a chain of `NotificationSignalExtractor`
implementations, configured in XML and loaded reflectively:

```xml
<!-- frameworks/base/core/res/res/values/config.xml (lines 3943-3961) -->
<string-array name="config_notificationSignalExtractors">
    <item>com.android.server.notification.NotificationChannelExtractor</item>
    <item>com.android.server.notification.CriticalNotificationExtractor</item>
    <item>com.android.server.notification.NotificationAdjustmentExtractor</item>
    <item>com.android.server.notification.BubbleExtractor</item>
    <item>com.android.server.notification.ValidateNotificationPeople</item>
    <item>com.android.server.notification.PriorityExtractor</item>
    <item>com.android.server.modes.ZenModeExtractor</item>
    <item>com.android.server.notification.ImportanceExtractor</item>
    <item>com.android.server.notification.AutogroupExtractor</item>
    <item>com.android.server.notification.VisibilityExtractor</item>
    <item>com.android.server.notification.BadgeExtractor</item>
</string-array>
```

The interface is minimal:

```java
// frameworks/base/services/core/java/com/android/server/notification/
//   NotificationSignalExtractor.java
public interface NotificationSignalExtractor {
    public void initialize(Context context, NotificationUsageStats usageStats);
    public RankingReconsideration process(NotificationRecord old, NotificationRecord notification);
    void setConfig(RankingConfig config);
    default void setGroupHelper(GroupHelper groupHelper) {}
    default void setRuleManager(NotificationRuleManager ruleManager) {}
}
```

Each extractor runs in sequence on every notification. If an extractor returns a
non-null `RankingReconsideration`, it is posted to the ranking thread for deferred
re-evaluation. `ValidateNotificationPeople` uses this for asynchronous contact
lookup, and `AutogroupExtractor` uses it for delayed regrouping.

#### Signal Extractor Chain

```mermaid
flowchart TD
    subgraph S1["Stage 1: Record & Context Extractors"]
        direction LR
        NR[NotificationRecord] --> E1[ChannelExtractor]
        E1 --> E2[CriticalNotificationExtractor]
        E2 --> E3[AdjustmentExtractor]
        E3 --> E4[BubbleExtractor]
    end

    subgraph S2["Stage 2: People, Priority & Importance"]
        direction LR
        E5[ValidateNotificationPeople] --> E6[PriorityExtractor]
        E6 --> E7[ZenModeExtractor]
        E7 --> E8[ImportanceExtractor]
    end

    subgraph S3["Stage 3: Grouping, Visibility & Output"]
        direction LR
        E9[AutogroupExtractor] --> E10[VisibilityExtractor]
        E10 --> E11[BadgeExtractor]
        E11 --> SORTED[Sorted NotificationList]
    end

    S1 --> S2 --> S3
```

### 28.1.7 The NotificationRecord

`NotificationRecord` is the server-side wrapper around `StatusBarNotification`.
It holds all the intermediate state produced by the signal extractors:

```java
// frameworks/base/services/core/java/com/android/server/notification/
//   NotificationRecord.java (lines 124-285, summarized)
public final class NotificationRecord {
    private final StatusBarNotification sbn;
    private float mContactAffinity;
    private boolean mIntercept;          // suppressed by DND
    private long mRankingTimeMs;
    private int mImportance;
    private int mSystemImportance;
    private int mAssistantImportance;
    private int mRuleImportance;
    private float mRankingScore;
    private int mCriticality;
    private NotificationChannel mChannel;
    private ShortcutInfo mShortcutInfo;
    private boolean mAllowBubble;
    private boolean mShowBadge;
    private int mSuppressedVisualEffects;
    private ArrayList<Notification.Action> mSystemGeneratedSmartActions;
    private ArrayList<CharSequence> mSmartReplies;
    private int mUserSentiment;
    private boolean mIsInterruptive;
    // ... many more fields
}
```

The Javadoc on the class states the critical threading rule:

> These objects should not be mutated unless the code is synchronized on
> `NotificationManagerService.mNotificationLock`, and any modification should
> be followed by a sorting of that list.

---

## 28.2 NotificationManagerService: Enqueue, Post, Cancel

### 28.2.1 Overview of the Notification Lifecycle

A notification goes through three distinct phases in the server:

1. **Enqueue** -- validation, channel lookup, rate limiting, `NotificationRecord` creation.
2. **Post** -- signal extraction, ranking sort, attention effects, listener dispatch.
3. **Cancel** -- removal from the list, listener notification, history archival.

#### Enqueue, Post, and Listener Dispatch Sequence

```mermaid
sequenceDiagram
    participant App
    participant NM as NotificationManager
    participant NMS as NotificationManagerService
    participant ENQ as EnqueueNotificationRunnable
    participant POST as PostNotificationRunnable
    participant Listeners as NotificationListeners
    participant SysUI as SystemUI

    App->>NM: notify(id, notification)
    NM->>NMS: enqueueNotificationWithTag() [Binder]
    NMS->>NMS: enqueueNotificationInternal()
    Note over NMS: Permission check, channel lookup,<br/>rate limit, fix notification
    NMS->>NMS: Create NotificationRecord
    NMS->>ENQ: post to handler thread
    ENQ->>ENQ: Check snooze state
    ENQ->>ENQ: Handle grouped notifications
    ENQ->>ENQ: Add to mEnqueuedNotifications
    ENQ->>POST: post to handler (or delay 250ms for NAS)
    POST->>POST: Check if app banned or blocked
    POST->>POST: Add to mNotificationList
    POST->>POST: extractSignals() + sort()
    POST->>POST: buzzBeepBlink() for attention
    POST->>Listeners: notifyListenersPostedAndLogLocked()
    Listeners->>SysUI: onNotificationPosted()
```

### 28.2.2 Phase 1: Enqueue

The entry point for the Binder call is the inner `INotificationManager.Stub`:

```java
// NotificationManagerService.java (line 4802)
public void enqueueNotificationWithTag(String pkg, String opPkg, String tag,
        int id, Notification notification, int userId) throws RemoteException {
    enqueueNotificationInternal(pkg, opPkg, Binder.getCallingUid(),
            Binder.getCallingPid(), tag, id, notification, userId,
            /* byForegroundService= */ false, /* isAppProvided= */ true);
}
```

The private `enqueueNotificationInternal()` method (starting at line 9840) performs
the following steps:

**Step 1 -- Validation:**
```java
if (pkg == null || notification == null) {
    throw new IllegalArgumentException("null not allowed: pkg=" + pkg
            + " id=" + id + " notification=" + notification);
}
```

**Step 2 -- User resolution:**
```java
final int userId = ActivityManager.handleIncomingUser(callingPid,
        callingUid, incomingUserId, true, false, "enqueueNotification", pkg);
```

**Step 3 -- UID resolution and security check:**
```java
notificationUid = resolveNotificationUid(opPkg, pkg, callingUid, userId);
if (notificationUid == INVALID_UID) {
    throw new SecurityException("Caller " + opPkg + ":" + callingUid
            + " trying to post for invalid pkg " + pkg);
}
```

**Step 4 -- Foreground service policy check:**
```java
final ServiceNotificationPolicy policy = mAmi.applyForegroundServiceNotification(
        notification, tag, id, pkg, userId);
```

**Step 5 -- Fix the notification:**
The `fixNotification()` method sanitizes the notification by:

- Stripping invalid actions.
- Enforcing maximum text lengths.
- Stripping `FLAG_AUTO_CANCEL` from foreground-service and user-initiated-job
  notifications.
- Setting `FLAG_NO_CLEAR` on MediaStyle notifications for apps targeting
  Android V+ (`ENFORCE_NO_CLEAR_FLAG_ON_MEDIA_NOTIFICATION`).
- Ensuring the notification has a valid channel ID.

(The `FLAG_NO_CLEAR` flag for foreground-service notifications is set later,
in `PostNotificationRunnable`, not here.)

**Step 6 -- Channel lookup:**
```java
// getNotificationChannelRestoreDeleted() is defined at line 10066; it is
// called from enqueueNotificationInternal() around line 9937.
final NotificationChannel channel = getNotificationChannelRestoreDeleted(
        pkg, callingUid, notificationUid, channelId, shortcutId);
if (channel == null) {
    // ... toast warning, return false
}
```

**Step 7 -- Create NotificationRecord:**
```java
final NotificationRecord r = new NotificationRecord(getContext(), n, channel);
r.setIsAppImportanceLocked(mPermissionHelper.isPermissionUserSet(pkg, userId));
r.setPostSilently(postSilently);
r.setFlagBubbleRemoved(false);
r.setPkgAllowedAsConvo(mMsgPkgsAllowedAsConvos.contains(pkg));
```

**Step 8 -- FGS importance floor:**

If the notification belongs to a foreground service or user-initiated job and
the channel importance is MIN or NONE, it is elevated to LOW. This happens only
when the user has not already locked the channel's importance after an FGS/UIJ
has been shown on that channel:

```java
if (notification.isFgsOrUij()) {
    if (((channel.getUserLockedFields() & NotificationChannel.USER_LOCKED_IMPORTANCE) == 0
                || !channel.isUserVisibleTaskShown())
            && (r.getImportance() == IMPORTANCE_MIN
                    || r.getImportance() == IMPORTANCE_NONE)) {
        channel.setImportance(IMPORTANCE_LOW);
        r.setSystemImportance(IMPORTANCE_LOW);
        // ... unlock USER_LOCKED_IMPORTANCE, mark task shown, persist channel
    }
}
```

**Step 9 -- Schedule EnqueueNotificationRunnable** on the handler thread,
carrying the `PostNotificationTracker` along.

Note that the post wake lock is acquired *before* any of these steps run: the
enqueue entry overload of `enqueueNotificationInternal()` (lines 9781-9800) calls

```java
PostNotificationTracker tracker = acquireWakeLockForPost(pkg, callingUid);
```

first, then hands the tracker to the private overload (line 9840) that performs
the validation, channel lookup, bitmap offloading, and record creation. The wake
lock timeout is 30 seconds (`POST_WAKE_LOCK_TIMEOUT`), ensuring the device
stays awake long enough to complete posting.

### 28.2.3 The EnqueueNotificationRunnable

Source: `NotificationManagerService.java`, line 11221.

This runnable executes on the handler thread, under `mNotificationLock`:

```java
protected class EnqueueNotificationRunnable implements Runnable {
    private final NotificationRecord r;
    private final int userId;
    // ...
```

Key operations:

1. **Snooze check** -- If the notification key was previously snoozed and the
   snooze timer has not elapsed, re-snooze it immediately:
   ```java
   final long snoozeAt = mSnoozeHelper.getSnoozeTimeForUnpostedNotification(
           r.getUser().getIdentifier(), r.getSbn().getPackageName(), r.getSbn().getKey());
   if (snoozeAt > currentTime) {
       (new SnoozeNotificationRunnable(r.getSbn().getKey(),
               snoozeAt - currentTime, null)).snoozeLocked(r);
       return false;
   }
   ```

2. **Copy ranking from existing record** -- If this is an update to an existing
   notification, ranking information is preserved:
   ```java
   NotificationRecord old = mNotificationsByKey.get(n.getKey());
   if (old != null) {
       r.copyRankingInformation(old);
   }
   ```

3. **Add to enqueue list:**
   ```java
   mEnqueuedNotifications.add(r);
   mTtlHelper.scheduleTimeoutLocked(r, SystemClock.elapsedRealtime());
   ```

4. **Bubble flags update:**
   ```java
   updateNotificationBubbleFlags(r, isAppForeground);
   ```

5. **Group handling:**
   ```java
   handleGroupedNotificationLocked(r, old, callingUid, callingPid);
   ```

6. **Dispatch to PostNotificationRunnable**, either immediately or with a
   250 ms delay if the Notification Assistant Service (NAS) is enabled:
   ```java
   if (mAssistants.isEnabled()) {
       mAssistants.onNotificationEnqueuedLocked(r);
       mHandler.postDelayed(
               new PostNotificationRunnable(r.getKey(), r.getSbn().getPackageName(),
                       r.getUid(), mTracker),
               DELAY_FOR_ASSISTANT_TIME);   // 250ms
   } else {
       mHandler.post(new PostNotificationRunnable(r.getKey(),
               r.getSbn().getPackageName(), r.getUid(), mTracker));
   }
   ```

### 28.2.4 The PostNotificationRunnable

Source: `NotificationManagerService.java`, line 11390.

This is where the notification becomes visible. Under `mNotificationLock`:

**Step 1 -- Find the enqueued record:**
```java
NotificationRecord r = findNotificationByListLocked(mEnqueuedNotifications, key);
if (r == null) {
    Slog.i(TAG, "Cannot find enqueued record for key: " + key);
    return false;
}
```

**Step 2 -- Block check:**
```java
if (!(notification.isMediaNotification() || isCallNotificationAndCorrectStyle)
        && (appBanned || isRecordBlockedLocked(r))) {
    mUsageStats.registerBlocked(r);
    return false;
}
```
Media and call-style notifications bypass the block check. All others are
suppressed if the app's notifications are disabled or the channel is blocked.

**Step 3 -- Add to the main notification list:**
```java
int index = indexOfNotificationLocked(n.getKey());
if (index < 0) {
    mNotificationList.add(r);           // new notification
    mUsageStats.registerPostedByApp(r);
} else {
    old = mNotificationList.get(index);  // update existing
    mNotificationList.set(index, r);
    mUsageStats.registerUpdatedByApp(r, old);
}
mNotificationsByKey.put(n.getKey(), r);
```

**Step 4 -- Signal extraction, auto-grouping, and sort:**
When `nmContextualDisplayLaunch()` is enabled (`NotificationManagerService.java:11538-11541`),
`mRankingHelper.extractSignals(old, r)` runs `AutogroupExtractor` directly inside
the extractor pipeline before `mRankingHelper.sort(mNotificationList)`.
Otherwise, `GroupHelper.onNotificationPosted()` runs inline (lines 11558-11582)
before `mRankingHelper.extractSignals(null, r)` and `mRankingHelper.sort(mNotificationList)`.

**Step 5 -- Attention effects (buzz-beep-blink):**
```java
buzzBeepBlinkLoggingCode = mAttentionHelper.buzzBeepBlinkLocked(r,
        createAttentionSignals(r));
```

**Step 6 -- Listener dispatch:**
```java
if (notification.getSmallIcon() != null) {
    notifyListenersPostedAndLogLocked(r, old, mTracker, maybeReport);
    posted = true;
} else {
    Slog.e(TAG, "Not posting notification without small icon: " + notification);
}
```

A notification *must* have a small icon to be posted. Without one, it is rejected
at this stage.

**Step 7 -- Clean up enqueue list:**
```java
for (int i = 0; i < N; i++) {
    final NotificationRecord enqueued = mEnqueuedNotifications.get(i);
    if (Objects.equals(key, enqueued.getKey())) {
        mEnqueuedNotifications.remove(i);
        break;
    }
}
```

### 28.2.5 Phase 3: Cancel

Cancellation can originate from many sources:

| Cancel Reason | Constant | Trigger |
|---------------|----------|---------|
| `REASON_CLICK` | 1 | User taps the notification |
| `REASON_CANCEL` | 2 | User swipes to dismiss |
| `REASON_CANCEL_ALL` | 3 | User taps "Clear all" |
| `REASON_APP_CANCEL` | 8 | App calls `cancel()` |
| `REASON_APP_CANCEL_ALL` | 9 | App calls `cancelAll()` |
| `REASON_LISTENER_CANCEL` | 10 | `NotificationListenerService.cancelNotification()` |
| `REASON_PACKAGE_BANNED` | 7 | Notifications disabled for package |
| `REASON_CHANNEL_BANNED` | 17 | Channel importance set to NONE |
| `REASON_SNOOZED` | 18 | User snoozes the notification |
| `REASON_TIMEOUT` | 19 | TTL expired (3-day default) |
| `REASON_GROUP_OPTIMIZATION` | 13 | Notification re-grouped |

(The reason constants are defined in
`frameworks/base/core/java/android/service/notification/NotificationListenerService.java`,
lines 234-291. See the full table in section 28.17.)

The cancel path runs on the handler thread inside `CancelNotificationRunnable`
(line 11035), which is scheduled from the various cancel entry points. The
app-facing Binder entry point is `INotificationManager.Stub.cancelNotificationWithTag()`
(line 4811); system-server components use the in-process
`NotificationManagerInternal` local service instead:

```java
// NotificationManagerService.java (line 9307) -- NotificationManagerInternalImpl,
// the private API only accessible to the system process (not a Binder method)
public void cancelNotification(String pkg, String opPkg, int callingUid,
        int callingPid, String tag, int id, int userId) {
    // ... cancelNotificationInternal(...) -> cancelNotificationLocked(...)
}
```

The private `cancelNotificationLocked()` method (line 12587) performs:

1. **Send delete intent** if the notification has a `deleteIntent`:
   ```java
   if (sendDelete) {
       sendDeleteIntent(r.getNotification().deleteIntent, r.getSbn().getPackageName());
   }
   ```

2. **Notify listeners** of the removal:
   ```java
   mListeners.notifyRemovedLocked(r, reason, r.getStats());
   ```

3. **Notify GroupHelper** for potential un-grouping:
   ```java
   mGroupHelper.onNotificationRemoved(r, mNotificationList, sendDelete);
   ```

4. **Clear attention effects:**
   ```java
   mAttentionHelper.clearEffectsLocked(canceledKey);
   ```

5. **Update group summary tracking:**
   ```java
   if (groupSummary != null && groupSummary.getKey().equals(canceledKey)) {
       mSummaryByGroupKey.remove(groupKey);
   }
   ```

6. **Archive for history:**
   ```java
   if (reason != REASON_CHANNEL_REMOVED) {
       mArchive.record(getSbnForArchive(r, reason), reason);
   }
   ```

### 28.2.6 TTL and Notification Timeout

Notifications have a 3-day time-to-live by default:

```java
// NotificationManagerService.java (line 681)
static final long NOTIFICATION_TTL = Duration.ofDays(3).toMillis();
```

Notifications older than 14 days at the time of posting are rejected:

```java
// NotificationManagerService.java (line 683)
static final long NOTIFICATION_MAX_AGE_AT_POST = Duration.ofDays(14).toMillis();
```

The `TimeToLiveHelper` class schedules an alarm to cancel each notification after
its TTL expires. This prevents zombie notifications from lingering indefinitely.

### 28.2.7 Rate Limiting

The service enforces per-package rate limiting to prevent notification storms:

```java
static final float DEFAULT_MAX_NOTIFICATION_ENQUEUE_RATE = 5f;
```

Toast posting has even stricter rate limits:

```java
// NotificationManagerService.java (lines 574-578)
private static final MultiRateLimiter.RateLimit[] TOAST_RATE_LIMITS = {
    MultiRateLimiter.RateLimit.create(3, Duration.ofSeconds(20)),
    MultiRateLimiter.RateLimit.create(5, Duration.ofSeconds(42)),
    MultiRateLimiter.RateLimit.create(6, Duration.ofSeconds(68)),
};
```

### 28.2.8 The Full Post Flow Diagram

```mermaid
flowchart TD
    A[App calls notify] --> A2[Acquire wake lock]
    A2 --> B[enqueueNotificationInternal]
    B --> C{pkg == null?}
    C -->|Yes| D[throw IllegalArgumentException]
    C -->|No| E[Resolve userId and UID]
    E --> F[Apply FGS notification policy]
    F --> G[fixNotification]
    G --> H[Look up NotificationChannel]
    H --> I{Channel found?}
    I -->|No| J[Show developer warning toast, return]
    I -->|Yes| K[Create NotificationRecord]
    K --> M[Post EnqueueNotificationRunnable]
    M --> N{Snoozed?}
    N -->|Yes| O[Re-snooze, return]
    N -->|No| P[Copy ranking from old record]
    P --> Q[Add to mEnqueuedNotifications]
    Q --> R[Handle grouped notifications]
    R --> S{NAS enabled?}
    S -->|Yes| T[Notify NAS, delay 250ms]
    S -->|No| U[Post immediately]
    T --> V[PostNotificationRunnable]
    U --> V
    V --> W{App banned or channel blocked?}
    W -->|Yes| X[Register blocked, return]
    W -->|No| Y[Add/update in mNotificationList]
    Y --> Z[extractSignals + sort]
    Z --> AA[buzzBeepBlink attention effects]
    AA --> AB{Has small icon?}
    AB -->|No| AC[Log error, return]
    AB -->|Yes| AD[notifyListenersPosted]
    AD --> AE[Remove from mEnqueuedNotifications]
    AE --> AF[Release wake lock]
```

---

## 28.3 Notification Channels and Groups

### 28.3.1 Introduction to Channels

Since Android 8.0 (API 26), every notification must be assigned to a
`NotificationChannel`. Channels give users fine-grained control over notification
behavior -- importance, sound, vibration, lights, and badge visibility can all
be configured per-channel. Once created, the channel's behavioral settings
become user-owned: the app cannot programmatically change them.

Source:
`frameworks/base/core/java/android/app/NotificationChannel.java`

### 28.3.2 Channel Properties

A `NotificationChannel` has these key properties:

| Property | Method | Description |
|----------|--------|-------------|
| ID | `getId()` | Immutable string identifier |
| Name | `getName()` | User-visible name |
| Description | `getDescription()` | User-visible description |
| Importance | `getImportance()` | Controls interruption level |
| Sound | `getSound()` | Custom notification sound URI |
| Vibration pattern | `getVibrationPattern()` | Custom vibration |
| Light color | `getLightColor()` | LED color |
| Show badge | `canShowBadge()` | App icon badge |
| Bypass DND | `canBypassDnd()` | Override Do Not Disturb |
| Lockscreen visibility | `getLockscreenVisibility()` | PUBLIC / PRIVATE / SECRET |
| Conversation ID | `getConversationId()` | Links to a parent channel for conversations |
| Bubble preference | `getAllowBubbles()` | Whether bubbles are allowed |

### 28.3.3 Importance Levels

Importance is the single most consequential property:

| Level | Constant | Value | Behavior |
|-------|----------|-------|----------|
| None | `IMPORTANCE_NONE` | 0 | Blocked -- not shown anywhere |
| Min | `IMPORTANCE_MIN` | 1 | Silent, no status bar icon |
| Low | `IMPORTANCE_LOW` | 2 | Silent, shown in shade |
| Default | `IMPORTANCE_DEFAULT` | 3 | Makes sound |
| High | `IMPORTANCE_HIGH` | 4 | Makes sound, heads-up display |
| Max | `IMPORTANCE_MAX` | 5 | Urgent, full-screen intent allowed |

### 28.3.4 Channel Groups

`NotificationChannelGroup` lets apps organize related channels. Each group can
be independently blocked by the user, which blocks all channels within it.

```java
// App code
NotificationChannelGroup group = new NotificationChannelGroup(
        "social", "Social Notifications");
notificationManager.createNotificationChannelGroup(group);

NotificationChannel channel = new NotificationChannel(
        "chat", "Chat Messages", NotificationManager.IMPORTANCE_HIGH);
channel.setGroup("social");
notificationManager.createNotificationChannel(channel);
```

### 28.3.5 System Reserved Channels

The `NotificationChannel.SYSTEM_RESERVED_IDS` list prevents apps from creating
channels with the IDs that the system reserves for its automatic classification
bundles. Attempting to create a channel with a reserved ID is silently ignored.

```java
// frameworks/base/core/java/android/app/NotificationChannel.java (lines 93-115)
public static final String PROMOTIONS_ID = "android.app.promotions";
public static final String SOCIAL_MEDIA_ID = "android.app.social";
public static final String NEWS_ID = "android.app.news";
public static final String RECS_ID = "android.app.recs";

public static final ArrayList<String> SYSTEM_RESERVED_IDS = new ArrayList<>(
        List.of(NEWS_ID, SOCIAL_MEDIA_ID, PROMOTIONS_ID, RECS_ID));
```

### 28.3.6 Channel Storage: PreferencesHelper

Server-side channel management lives in `PreferencesHelper`:

```java
// frameworks/base/services/core/java/com/android/server/notification/
//   PreferencesHelper.java (line 125)
public class PreferencesHelper implements RankingConfig {
    private static final String TAG = "NotificationPrefHelper";
    private final int XML_VERSION;
    static final int NOTIFICATION_CHANNEL_COUNT_LIMIT = 5000;
    static final int NOTIFICATION_CHANNEL_GROUP_COUNT_LIMIT = 6000;
    private static final int NOTIFICATION_CHANNEL_DELETION_RETENTION_DAYS = 30;
    // ...
}
```

Channel preferences are serialized to XML and stored per-user. When a channel
is deleted, it is retained (soft-deleted) for 30 days to preserve user settings
in case the app re-creates it.

### 28.3.7 The NotificationChannelExtractor

The first extractor in the pipeline is `NotificationChannelExtractor`. It looks
up the channel from `PreferencesHelper` and attaches it to the `NotificationRecord`:

```java
// frameworks/base/services/core/java/com/android/server/notification/
//   NotificationChannelExtractor.java
public class NotificationChannelExtractor implements NotificationSignalExtractor {
    // Sets r.mChannel from PreferencesHelper lookup
}
```

This must run first because all subsequent extractors depend on channel properties
(importance, DND bypass, visibility, etc.).

### 28.3.8 Classification Channels

Android 16 introduced automatic classification channels for bundling
notifications by type. Android 17 keeps them as the four reserved channel
IDs listed in section 28.3.5:

```java
// frameworks/base/core/java/android/app/NotificationChannel.java (lines 93-115)
public static final String PROMOTIONS_ID = "android.app.promotions";
public static final String SOCIAL_MEDIA_ID = "android.app.social";
public static final String NEWS_ID = "android.app.news";
public static final String RECS_ID = "android.app.recs";
```

The Notification Assistant Service classifies a notification with the
`Adjustment.KEY_TYPE` adjustment, for example as news or promotions. When it does,
the system maps that type onto one of these reserved channels (or a dynamic
bundle channel when `nmContextualDisplayLaunch()` is active). This gives the user
more consistent control. See `getChannelIdForBundleType(int type)` in
`NotificationChannel.java`, lines 1530-1547.

Apps cannot create channels with these IDs, so the classification
bundles always belong to the system. Android 17 also adds the inverse
`Adjustment.KEY_UNCLASSIFY` key. With this key the assistant can pull a
notification back out of a classification bundle when it decides the
classification was wrong.

### 28.3.9 Channel Lifecycle Diagram

```mermaid
stateDiagram-v2
    [*] --> Created: App calls createNotificationChannel
    Created --> Active: Notification posted on this channel
    Active --> UserModified: User changes settings in System Settings
    UserModified --> Active: New notification uses modified settings
    Active --> Deleted: App calls deleteNotificationChannel
    Deleted --> SoftDeleted: Retained for 30 days
    SoftDeleted --> Restored: App recreates with same ID
    SoftDeleted --> Purged: 30 days elapsed
    Restored --> Active
    Active --> Blocked: User sets importance to NONE
    Blocked --> Active: User re-enables
    UserModified --> Blocked: User sets importance to NONE
```

---

## 28.4 Notification Ranking

### 28.4.1 Overview

Notification ranking determines the order in which notifications appear in the
shade and which ones get to interrupt the user. The ranking pipeline has two
stages:

1. **Signal extraction** -- Each `NotificationSignalExtractor` writes signals
   onto the `NotificationRecord`.
2. **Sorting** -- The comparator uses these signals to produce a final ordering.

Source: `frameworks/base/services/core/java/com/android/server/notification/RankingHelper.java`

### 28.4.2 RankingHelper: The Orchestrator

```java
// RankingHelper.java (line 35)
public class RankingHelper {
    private final NotificationSignalExtractor[] mSignalExtractors;
    private final Comparator mPreliminaryComparator;
    private final GlobalSortKeyComparator mFinalComparator = new GlobalSortKeyComparator();
```

The `extractSignals()` method runs every extractor in order:

```java
// RankingHelper.java (line 97)
public void extractSignals(NotificationRecord old, NotificationRecord r) {
    final int N = mSignalExtractors.length;
    for (int i = 0; i < N; i++) {
        NotificationSignalExtractor extractor = mSignalExtractors[i];
        try {
            RankingReconsideration recon = extractor.process(old, r);
            if (recon != null) {
                mRankingHandler.requestReconsideration(recon);
            }
        } catch (Throwable t) {
            Slog.w(TAG, "NotificationSignalExtractor failed.", t);
        }
    }
}
```

The `sort()` method performs a two-pass sort:

```java
// RankingHelper.java (line 112)
public void sort(ArrayList<NotificationRecord> notificationList) {
    // Pass 1: Preliminary sort by ranking time
    notificationList.sort(mPreliminaryComparator);

    // Pass 2: Assign global sort keys with group awareness
    for (int i = 0; i < N; i++) {
        record.setAuthoritativeRank(i);
        // Nominate group proxies (prefer children over summaries)
    }

    // Global sort key format:
    //   crtcl=...:intrsv=2:grnk=...:gsmry=...:<group_sort_key>:rnk=...
}
```

### 28.4.3 NotificationTimeComparator

The preliminary comparator sorts by ranking time (most recent first):

```java
// frameworks/base/services/core/java/com/android/server/notification/
//   NotificationTimeComparator.java
public class NotificationTimeComparator implements Comparator<NotificationRecord> {
    @Override
    public int compare(NotificationRecord left, NotificationRecord right) {
        return -1 * Long.compare(left.getRankingTimeMs(), right.getRankingTimeMs());
    }
}
```

### 28.4.4 Global Sort Key

After preliminary sorting, `RankingHelper.sort()` assigns a global sort key to
each notification. The emitted key (RankingHelper.java, lines 158-168) encodes
multiple dimensions:

```
crtcl=<criticality> : intrsv=<char> : grnk=<group_rank> : gsmry=<is_group_summary> : <group_sort_key> : rnk=<rank>
```

This multi-level key ensures:

- Critical notifications (marked by `CriticalNotificationExtractor`) appear at
  the top -- criticality is the leading discriminator.
- Grouped notifications stay together.
- Within a group, the summary appears before children.
- Within children, the developer-provided sort key is honored.

The `intrsv=` component is a vestige. The source hardcodes
`char intrusiveRank = '2';` for every record, so intrusiveness no longer
affects the ordering. The old `is_recently_intrusive` name survives only in a
source comment.

### 28.4.5 The Extractors in Detail

#### NotificationChannelExtractor
Resolves the `NotificationChannel` from `PreferencesHelper` and sets it on the
record. All downstream extractors depend on this.

#### NotificationAdjustmentExtractor
Applies adjustments from the Notification Assistant Service (NAS). Adjustments
can modify importance, people references, smart actions, smart replies, and
classification type.

```java
// Adjustment keys allowed by default (NotificationManagerService.java, lines 545-559)
static final String[] DEFAULT_ALLOWED_ADJUSTMENTS = new String[] {
    Adjustment.KEY_PEOPLE,
    Adjustment.KEY_SNOOZE_CRITERIA,
    Adjustment.KEY_USER_SENTIMENT,
    Adjustment.KEY_CONTEXTUAL_ACTIONS,
    Adjustment.KEY_TEXT_REPLIES,
    Adjustment.KEY_IMPORTANCE,
    Adjustment.KEY_IMPORTANCE_PROPOSAL,
    Adjustment.KEY_SENSITIVE_CONTENT,
    Adjustment.KEY_RANKING_SCORE,
    Adjustment.KEY_NOT_CONVERSATION,
    Adjustment.KEY_TYPE,
    Adjustment.KEY_SUMMARIZATION,
    KEY_NOTIFICATION_RULES   // new in Android 17
};
```

The full set of adjustment keys the assistant may emit is declared in
`frameworks/base/core/java/android/service/notification/Adjustment.java`. Android
17 expands it well beyond the defaults above. It adds `KEY_UNCLASSIFY` (undo a
classification) and `KEY_DYNAMIC_BUNDLE` (place a notification into a dynamic
bundle). It also adds the contextual-mode keys `KEY_NOTIFICATION_RULES`,
`KEY_SOUND`, `KEY_LIGHT`, `KEY_HIGHLIGHT`, `KEY_MODE_BREAKTHROUGH_LIST`, and
`KEY_BREAKTHROUGH_ALL_MODES`. The contextual
keys are guarded by the `nm_contextual_display_launch` flag and are covered in
section 28.21.

#### BubbleExtractor
Determines whether a notification can be presented as a bubble. Requirements:

- Device supports bubbles (`config_supportsBubble`).
- Not a low-RAM device.
- The notification is a conversation.
- It has a valid `ShortcutInfo`.
- It is not a foreground service or user-initiated job notification.
- User has enabled bubbles globally and per-app.

```java
// BubbleExtractor.java (line 86)
boolean notifCanPresentAsBubble = canPresentAsBubble(record)
        && !mActivityManager.isLowRamDevice()
        && record.isConversation()
        && record.getShortcutInfo() != null
        && !record.getNotification().isFgsOrUij();
```

#### ValidateNotificationPeople
Resolves people references (URIs, phone numbers, email addresses) against the
Contacts database. Sets the `contactAffinity` on the record (`NotificationRecord.java:144-158`):

```java
// NotificationRecord.java (lines 144-158)
public static final float CONTACT_LEVEL_NONE = 0f;
public static final float CONTACT_LEVEL_CONTACT = 0.5f;
public static final float CONTACT_LEVEL_STARRED_CONTACT = 1f;
```

This extractor can return a `RankingReconsideration` for asynchronous contact
resolution, which re-sorts notifications once the lookup completes.

#### PriorityExtractor
Sets the package priority based on channel configuration.

#### ZenModeExtractor
Lives in `com.android.server.modes` (`ZenModeExtractor.java`) and consults
`ZenModeHelper` or `ContextualModeManagerInternal` (`refactor_modes_code`) to
determine whether DND or active modes suppress the notification. Sets `mIntercept`
and `mSuppressedVisualEffects` on the record.

#### ImportanceExtractor
Calls `record.calculateImportance()`, which resolves the final importance from
the channel importance, system importance override, assistant importance, and
rule importance:

```java
// ImportanceExtractor.java (line 44)
record.calculateImportance();
```

#### AutogroupExtractor
Added in Android 17 QPR2 (`AutogroupExtractor.java:45`), gated by
`nm_contextual_display_launch`, to fold auto-grouping directly into signal
extraction. It calls `mGroupHelper.onNotificationPosted()` and returns a 3-second
`RankingReconsideration` (`DELAY_FORCE_REGROUP_TIME = 3000` at line 54) when
regrouping should wait for an app to finish posting a group.

#### VisibilityExtractor
Sets the lockscreen visibility based on channel settings and system-wide
sensitive content policies.

#### BadgeExtractor
Determines whether the notification should produce an app icon badge, consulting
the channel's `canShowBadge()` setting and DND suppression.

#### CriticalNotificationExtractor
Runs immediately after `NotificationChannelExtractor` to mark automotive and
critical system notifications for priority placement above all other
notifications.

### 28.4.6 Ranking Reconsideration

Some extractors cannot complete synchronously. The `RankingReconsideration`
mechanism allows deferred re-evaluation:

```java
// RankingHelper.java, inside extractSignals() (lines 102-105)
RankingReconsideration recon = extractor.process(old, r);
if (recon != null) {
    mRankingHandler.requestReconsideration(recon);
}
```

The reconsideration runs on the ranking thread (`MESSAGE_RECONSIDER_RANKING = 1000`).
After it completes, a sort update (`MESSAGE_RANKING_SORT = 1001`) is triggered
and listeners are notified of the ranking change.

### 28.4.7 Ranking Pipeline Diagram

```mermaid
flowchart TD
    subgraph Extractors
        subgraph Ext1["1. Context"]
            direction LR
            CE[ChannelExtractor] --> CRIT[CriticalNotificationExtractor]
            CRIT --> AE[AdjustmentExtractor]
            AE --> BE[BubbleExtractor]
        end

        subgraph Ext2["2. People, Priority & Grouping"]
            VNP[ValidateNotificationPeople] --> PE[PriorityExtractor]
            PE --> ZME[ZenModeExtractor]
            ZME --> IE[ImportanceExtractor]
            IE --> AGE[AutogroupExtractor]
        end

        subgraph Ext3["3. Visibility & Badges"]
            VE[VisibilityExtractor] --> BADGE[BadgeExtractor]
        end

        Ext1 --> VNP
        AGE --> VE
    end

    RECON["RankingReconsideration<br/>on ranking thread"]

    subgraph Sorting["Sorting & Output"]
        direction LR
        PRELIM["Preliminary Sort<br/>by RankingTime"] --> GSK["Assign Global Sort Keys<br/>with group proxy"]
        GSK --> FINAL["Final Sort<br/>by GlobalSortKey"]
        FINAL --> RANKING["Ranking Update<br/>sent to Listeners"]
    end

    BADGE --> PRELIM
    VNP -.->|async| RECON
    AGE -.->|3s delay| RECON
    RECON -.->|re-sort| GSK
```

### 28.4.8 Interruptiveness

A notification is considered "visually interruptive" if it is new or if its
content has changed meaningfully. The `isVisuallyInterruptive()` method
(line 11676) compares old and new extras for changes in title, text, progress,
and large icon. Interruptive notifications get their ranking time reset, pushing
them to the top of the shade.

---

## 28.5 Do Not Disturb (ZenModeHelper and ZenPolicy)

### 28.5.1 Overview

Do Not Disturb (DND) in Android is managed by `ZenModeHelper` in
`com.android.server.modes`. In Android 17 QPR2, `ContextualModeManagerService`
(`SystemServer.java:2398`) centralizes modes and DND management in
`system_server` behind the `refactor_modes_code` flag
(`notification.aconfig:453`). It coordinates the DND state machine, evaluates
rules, and tells the notification pipeline which notifications to intercept. DND
is not a simple on/off switch -- it supports multiple simultaneous rules, each
with its own policy.

Source files:

| File | Role |
|------|------|
| `modes/ContextualModeManagerService.java` | Centralized modes service (`refactor_modes_code`) |
| `modes/ZenModeHelper.java` | Central DND state management |
| `modes/ZenModeFiltering.java` | Notification intercept logic |
| `modes/ZenModeConditions.java` | Rule condition evaluation |
| `modes/ZenModeExtractor.java` | Signal extractor integration |
| `ZenModeConfig.java` | Configuration data model |
| `ZenPolicy.java` | Per-rule policy specification |
| `modes/ConditionProviders.java` | Manages condition provider services |

### 28.5.2 Zen Modes

```java
// Settings.Global
ZEN_MODE_OFF = 0;                    // DND off
ZEN_MODE_IMPORTANT_INTERRUPTIONS = 1; // Priority only
ZEN_MODE_NO_INTERRUPTIONS = 2;       // Total silence
ZEN_MODE_ALARMS = 3;                 // Alarms only
```

### 28.5.3 ZenModeHelper Architecture

```java
// frameworks/base/services/core/java/com/android/server/modes/
//   ZenModeHelper.java (lines 153-213, summarized)
public class ZenModeHelper {
    private final ZenModeFiltering mFiltering;
    private final ZenModeConditions mConditions;
    final SparseArray<ZenModeConfig> mConfigs;  // per-user
    protected int mZenMode;
    protected NotificationManager.Policy mConsolidatedPolicy;
    private ZenDeviceEffects mConsolidatedDeviceEffects;
    private DeviceEffectsApplier mDeviceEffectsApplier;
}
```

The `mConsolidatedPolicy` merges all active rules into a single effective policy.
This consolidated policy is what `ZenModeFiltering` uses to make intercept
decisions.

### 28.5.4 ZenModeConfig and Rules

The `ZenModeConfig` holds:

- The manual rule (user-activated DND).
- A map of `AutomaticZenRule` objects keyed by rule ID.
- Per-rule conditions (time-based, event-based, driving, etc.).

Each `AutomaticZenRule` has:

- An owner package.
- A `ConditionProvider` component.
- A `ZenPolicy` that describes what the rule allows.
- A trigger description.

Rule limit per package:
```java
// ZenModeHelper.java (line 161)
static final int RULE_LIMIT_PER_PACKAGE = 100;
```

### 28.5.5 Automatic Zen Rules and Conditions

Automatic rules are activated by `ConditionProvider` services. Built-in providers:

| Provider | Class | Trigger |
|----------|-------|---------|
| Schedule | `ScheduleConditionProvider` | Time-of-day schedules |
| Event | `EventConditionProvider` | Calendar events |
| Countdown | `CountdownConditionProvider` | Timed DND (e.g., "1 hour") |

Apps can register their own `ConditionProviderService` to create custom rules
(e.g., "DND when driving").

### 28.5.6 ZenPolicy

`ZenPolicy` (API 29+) gives fine-grained control per rule:

```java
// frameworks/base/core/java/android/service/notification/ZenPolicy.java
//   (fields at lines 145-151)
public final class ZenPolicy {
    // Per-category state lists (not bitmasks): one entry per category
    private List<Integer> mPriorityCategories;  // calls, messages, conversations, etc.
    private List<Integer> mVisualEffects;       // full-screen intents, lights, peek,
                                                // status bar, badge, ambient, notification list

    // Sender filters: anyone, contacts, starred, none
    private @PeopleType int mPriorityMessages = PEOPLE_TYPE_UNSET;
    private @PeopleType int mPriorityCalls = PEOPLE_TYPE_UNSET;
    private @ConversationSenders int mConversationSenders = CONVERSATION_SENDERS_UNSET;
    // ...
}
```

### 28.5.7 The Filtering Decision

`ZenModeFiltering.shouldIntercept()` is the core decision function. It is called
from `ZenModeExtractor.process()` during signal extraction:

#### Zen Mode Interception Flow

```mermaid
flowchart TD
    A[ZenModeExtractor.process] --> B{DND active?}
    B -->|No| C[mIntercept = false]
    B -->|Yes| D[ZenModeFiltering.shouldIntercept]
    D --> E{Total silence?}
    E -->|Yes| F[Intercept everything]
    D --> G{Alarms only?}
    G -->|Yes| H{Is alarm/media?}
    H -->|Yes| I[Allow]
    H -->|No| J[Intercept]
    D --> K{Priority only?}
    K -->|Yes| L{Is call?}
    L -->|Yes| M[Check call policy]
    K -->|Yes| N{Is message?}
    N -->|Yes| O[Check message policy]
    K -->|Yes| P{Is conversation?}
    P -->|Yes| Q[Check conversation policy]
    K -->|Yes| R{Can bypass DND?}
    R -->|Yes| S[Allow]
    R -->|No| T[Intercept]
    M --> U{Repeat caller?}
    U -->|Yes| V[Allow]
    M --> W{Matches sender filter?}
    W -->|Yes| X[Allow]
    W -->|No| Y[Intercept]
```

### 28.5.8 Repeat Caller Detection

When DND allows repeat callers, the system tracks recent calls:

```java
// ZenModeFiltering.java (line 56)
static final RepeatCallers REPEAT_CALLERS = new RepeatCallers();
```

The threshold period is 15 minutes by default. If the same caller calls twice
within it, the second call is allowed through. This happens even if the caller
does not match the priority filter.

### 28.5.9 Device Effects

Since Android 15, DND rules can specify `ZenDeviceEffects`:

```java
// ZenModeHelper.java (line 202)
private ZenDeviceEffects mConsolidatedDeviceEffects = new ZenDeviceEffects.Builder().build();
```

Device effects include:

- Grayscale display.
- Suppress ambient display.
- Dim wallpaper.
- Night mode override.

These are applied through a `DeviceEffectsApplier`. When `refactorModesCode()` is
false, `NotificationManagerService` installs `DefaultDeviceEffectsApplier` during
boot (`NotificationManagerService.java:3860-3866`); when `refactorModesCode()` is
true, `ContextualModeManagerService` owns the applier instead. Another
`system_server` component can override the default before that point via
`NotificationManagerInternal.setDeviceEffectsApplier()` (legacy path) or
`ContextualModeManagerInternal`, forwarding to
`ZenModeHelper.setDeviceEffectsApplier()` (line 370):

```java
// ZenModeHelper.java (line 370)
void setDeviceEffectsApplier(@NonNull DeviceEffectsApplier deviceEffectsApplier) {
    mDeviceEffectsApplier = deviceEffectsApplier;
    applyConsolidatedDeviceEffects(ORIGIN_INIT);
}
```

### 28.5.10 Implicit Rules (Android 15+)

Starting with Android V (API 35), app calls to `setInterruptionFilter()` and
`setNotificationPolicy()` create implicit `AutomaticZenRule` objects instead of
directly modifying the global DND state:

```java
// NotificationManagerService.java (line 205) and
// ContextualModeManagerService.java (line 204)
@ChangeId
@EnabledSince(targetSdkVersion = Build.VERSION_CODES.VANILLA_ICE_CREAM)
static final long MANAGE_GLOBAL_ZEN_VIA_IMPLICIT_RULES = 308670109L;
```

This change allows the system to properly track which app activated DND and
prevents apps from accidentally overriding each other's DND settings.

The change is
gated on the app's target SDK (`VANILLA_ICE_CREAM`, API 35). For that reason, an app keeps the
legacy global-DND behavior until it targets Android 15 or newer. Android 17
continues to enforce it. Android 17 also tightened the bookkeeping around these
transitions. The "zenOrigin" recorded for `setInterruptionFilter()` and
`setZenMode()` was corrected. This lets the audit trail attribute each DND change to
the right caller (see the `zenOrigin` handling in `ZenModeHelper.java`).

### 28.5.11 Suppressed Visual Effects

DND can suppress specific visual effects while still allowing the notification
to exist. The suppressed effects bitmap:

| Effect | Constant | Description |
|--------|----------|-------------|
| Screen off effects | `SUPPRESSED_EFFECT_SCREEN_OFF` | Suppress when screen off |
| Screen on effects | `SUPPRESSED_EFFECT_SCREEN_ON` | Suppress when screen on |
| Full-screen intent | `SUPPRESSED_EFFECT_FULL_SCREEN_INTENT` | Block FSI |
| Peek (heads-up) | `SUPPRESSED_EFFECT_PEEK` | No heads-up |
| Status bar | `SUPPRESSED_EFFECT_STATUS_BAR` | No status bar icon |
| Badge | `SUPPRESSED_EFFECT_BADGE` | No app badge |
| Ambient | `SUPPRESSED_EFFECT_AMBIENT` | No ambient display |
| Notification list | `SUPPRESSED_EFFECT_NOTIFICATION_LIST` | Hide from shade |
| Lights | `SUPPRESSED_EFFECT_LIGHTS` | No LED |

---

## 28.6 Notification Listeners (NotificationListenerService)

### 28.6.1 Overview

`NotificationListenerService` is the mechanism by which apps (including SystemUI)
receive notification events. It is a bound service managed by the
`ManagedServices` framework. When a listener is enabled, NMS binds to it and
dispatches notification posted, removed, and ranking update events.

Source files:

| File | Role |
|------|------|
| `NotificationListenerService.java` | SDK API (app-side) |
| `ManagedServices.java` | Service lifecycle management |
| `NotificationListeners` (inner class in NMS) | Server-side dispatch |

### 28.6.2 The ManagedServices Framework

`NotificationListeners` extends `ManagedServices`, which handles:

- Service discovery via `PackageManager` queries.
- Binding and unbinding.
- User profile awareness (which users the listener serves).
- Persistent configuration in Secure settings.

```java
// NotificationManagerService.java (line 15311)
public class NotificationListeners extends ManagedServices {
    static final String TAG_ENABLED_NOTIFICATION_LISTENERS = "enabled_listeners";
    // ...
}
```

The config for listeners:

```java
// NotificationListeners (line 15440)
public Config getConfig() {
    Config c = new Config();
    c.caption = "notification listener";
    c.serviceInterface = NotificationListenerService.SERVICE_INTERFACE;
    c.secureSettingName = Secure.ENABLED_NOTIFICATION_LISTENERS;
    c.bindPermission =
            android.Manifest.permission.BIND_NOTIFICATION_LISTENER_SERVICE;
    c.settingsAction = Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS;
    return c;
}
```

### 28.6.3 Binding Flags

Notification listeners use specific binding flags to manage memory pressure:

```java
// NotificationListeners (line 15426)
protected long getBindFlags() {
    return BIND_AUTO_CREATE
         | BIND_FOREGROUND_SERVICE
         | BIND_NOT_PERCEPTIBLE       // reduce memory pressure
         | BIND_ALLOW_WHITELIST_MANAGEMENT
         | freezeFlags;               // BIND_ALLOW_FREEZE for idle NLS
}
```

The `BIND_NOT_PERCEPTIBLE` flag is notable. It tells the system that too many
third-party listeners could cause memory pressure. So they should be treated
as lower priority for OOM adjustment purposes. When
`com.android.server.notification.allow_freezing_idle_nls`
(`frameworks/base/services/core/java/com/android/server/notification/flags.aconfig:100`,
`ENABLED` and `READ_ONLY` in `cp4a` and `trunk_staging`) is active,
`NotificationListeners.getBindFlags()` (`NotificationManagerService.java:15426-15437`) adds
`BIND_ALLOW_FREEZE` atop `BIND_SIMULATE_ALLOW_FREEZE`. This lets ActivityManager's app
freezer suspend idle listener processes between notification callbacks.

To harden binding across rapid unbind/rebind cycles, Android 17 QPR2 adds
`managed_services_discard_zombie_callbacks` and `ignore_duplicate_bindings`
(`frameworks/base/services/core/java/com/android/server/notification/flags.aconfig:90, 107`).
`ManagedServices` tracks each active binding attempt in
`mServicesBoundWithConnection` (`ManagedServices.java:185`), discarding and
unbinding stale `onServiceConnected()` callbacks that arrive after a newer bind
or `unregisterServiceLocked()` (`ManagedServices.java:1983-1998`).

### 28.6.4 Listener Callbacks

The listener receives these key callbacks:

```java
// NotificationListenerService.java (SDK API)
public void onNotificationPosted(StatusBarNotification sbn, RankingMap rankingMap);
public void onNotificationRemoved(StatusBarNotification sbn, RankingMap rankingMap,
        int reason);
public void onNotificationRankingUpdate(RankingMap rankingMap);
public void onListenerConnected();
public void onListenerDisconnected();
public void onNotificationChannelModified(String pkg, UserHandle user,
        NotificationChannel channel, int modificationType);
```

### 28.6.5 Filter Types

Listeners can request to receive only specific categories of notifications:

```java
// NotificationListenerService.java
static final int FLAG_FILTER_TYPE_CONVERSATIONS = 1;
static final int FLAG_FILTER_TYPE_ALERTING = 2;
static final int FLAG_FILTER_TYPE_SILENT = 4;
static final int FLAG_FILTER_TYPE_ONGOING = 8;
```

### 28.6.6 Trim Levels

Privileged listeners can request trimmed notification data:

```java
public static final int TRIM_FULL = 0;   // all data
public static final int TRIM_LIGHT = 1;  // no ticker/content/bigContent/headsUp
        // views, no large icon, and drops the EXTRA_LARGE_ICON,
        // EXTRA_LARGE_ICON_BIG, EXTRA_PICTURE, EXTRA_BIG_TEXT extras
        // (the rest of the extras Bundle is retained)
```

The trim API is a hidden/system API (both constants and
`setOnNotificationPostedTrim()` are annotated `@hide @removed @SystemApi`), so
ordinary third-party listeners cannot call it. Every listener starts at
`TRIM_FULL` by default; only system or privileged listeners can request
`TRIM_LIGHT` to reduce IPC overhead.

### 28.6.7 Trusted vs. Untrusted Listeners

Recent AOSP versions introduce the concept of "trusted" listeners for sensitive
content redaction:

```java
// NotificationListeners (line 15342)
@GuardedBy("mTrustedListenerUids")
private final ArraySet<Integer> mTrustedListenerUids = new ArraySet<>();
```

When the `redactSensitiveNotificationsFromUntrustedListeners` flag is enabled,
listeners not in the trusted set receive redacted notification content. A
listener is trusted (`isAppTrustedNotificationListenerService()`,
`NotificationManagerService.java` lines 16007-16046) in any of these cases. It
holds the `RECEIVE_SENSITIVE_NOTIFICATIONS` permission. It is platform-signed.
It is allowed the `OP_RECEIVE_SENSITIVE_NOTIFICATIONS` app-op. It has a
`CompanionDeviceManager` association.

SystemUI qualifies because it is
platform-signed, not because of its `STATUS_BAR_SERVICE` permission (that
permission is checked separately, only to mark a listener as `isSystemUi`).

### 28.6.8 The Notification Assistant Service (NAS)

`NotificationAssistantService` is a special type of listener that can modify
notifications before they are posted. Only one NAS can be active at a time
(typically the system-provided intelligence service).

The NAS flow:

#### Notification Assistant Adjustment Flow

```mermaid
sequenceDiagram
    participant NMS
    participant NAS as NotificationAssistantService
    participant Listeners

    NMS->>NAS: onNotificationEnqueued(sbn)
    NAS->>NMS: adjustNotification(adjustment)
    Note over NMS: Apply adjustment to NotificationRecord<br/>(importance, smart replies, classification)
    NMS->>NMS: PostNotificationRunnable (after 250ms delay)
    NMS->>Listeners: onNotificationPosted(sbn, ranking)
```

Supported adjustment keys:

| Key | Effect |
|-----|--------|
| `KEY_IMPORTANCE` | Override importance |
| `KEY_IMPORTANCE_PROPOSAL` | Suggest importance (user can override) |
| `KEY_PEOPLE` | Attach people references |
| `KEY_SNOOZE_CRITERIA` | Suggest snooze options |
| `KEY_USER_SENTIMENT` | Set user sentiment (positive/neutral/negative) |
| `KEY_CONTEXTUAL_ACTIONS` | Add smart actions |
| `KEY_TEXT_REPLIES` | Add smart replies |
| `KEY_RANKING_SCORE` | Set ranking score |
| `KEY_SENSITIVE_CONTENT` | Mark as sensitive |
| `KEY_NOT_CONVERSATION` | Override conversation detection |
| `KEY_TYPE` | Classify (news, promotions, recommendations) |
| `KEY_SUMMARIZATION` | AI-generated summary |
| `KEY_GROUP_KEY` | Reassign the notification's group (since Android 8) |
| `KEY_UNCLASSIFY` | Undo a previous classification (Android 17) |
| `KEY_NOTIFICATION_RULES` | Rule IDs the notification matches (Android 17) |
| `KEY_DYNAMIC_BUNDLE` | Place into a dynamic bundle (Android 17) |

The Android 17 contextual keys (`KEY_NOTIFICATION_RULES`, `KEY_SOUND`,
`KEY_LIGHT`, `KEY_HIGHLIGHT`, `KEY_MODE_BREAKTHROUGH_LIST`,
`KEY_BREAKTHROUGH_ALL_MODES`) are described in section 28.21. The system also
"undoes" an adjustment automatically when the key it depends on is no longer
supported. So a stale assistant suggestion does not keep affecting a
notification after a feature flag is turned off.

### 28.6.9 Listener Lifecycle Diagram

```mermaid
stateDiagram-v2
    [*] --> Discovered: PackageManager scan
    Discovered --> Enabled: User grants permission
    Enabled --> Binding: ManagedServices.bindService
    Binding --> Connected: onServiceConnected
    Connected --> Active: onListenerConnected + ranking update
    Active --> Active: onNotificationPosted/Removed/RankingUpdate
    Active --> Rebinding: Process died
    Rebinding --> Connected: Auto-reconnect
    Active --> Disabled: User revokes permission
    Disabled --> [*]
```

---

## 28.7 Conversation Notifications

### 28.7.1 Overview

Conversation notifications represent messages from real people. They receive
special treatment in the notification shade: a dedicated section, the ability
to become bubbles, and richer presentation including the sender's avatar.

A notification qualifies as a conversation if:

1. It uses `MessagingStyle`.
2. It references a valid sharing shortcut via `setShortcutId()`.
3. The shortcut has `Person` data attached.

### 28.7.2 ShortcutInfo Integration

The `ShortcutHelper` class manages the lifecycle of shortcuts referenced by
notifications:

```java
// frameworks/base/services/core/java/com/android/server/notification/
//   ShortcutHelper.java (class at line 48; fields at lines 73, 78)
public class ShortcutHelper {
    private final HashMap<String, HashMap<String, String>> mActiveShortcutBubbles;
    private final LauncherApps.ShortcutChangeCallback mShortcutChangeCallback;
}
```

When a notification is posted, `ShortcutHelper` queries the shortcut service:

```java
// ShortcutHelper uses these query flags:
FLAG_GET_PERSONS_DATA     // include Person objects
FLAG_MATCH_CACHED         // match cached shortcuts
FLAG_MATCH_DYNAMIC        // match dynamic shortcuts
FLAG_MATCH_PINNED_BY_ANY_LAUNCHER  // match pinned shortcuts
```

The helper also listens for shortcut removal events to clean up associated
bubbles.

### 28.7.3 ValidateNotificationPeople

The `ValidateNotificationPeople` extractor resolves people references against
the contacts database. It uses an LRU cache for performance:

```java
// ValidateNotificationPeople.java (lines 73-74)
private static final int MAX_PEOPLE = 10;
private static final int PEOPLE_CACHE_SIZE = 200;
```

Contact affinity levels:

- `NONE (0f)` -- no valid contact reference.
- `VALID_CONTACT (0.5f)` -- references a real contact.
- `STARRED_CONTACT (1f)` -- references a starred/favorite contact.

These affinity values feed into DND filtering decisions (starred contacts
can bypass DND) and ranking.

### 28.7.4 Conversation Detection in NotificationRecord

```java
// NotificationRecord.java (relevant fields)
private ShortcutInfo mShortcutInfo;
private boolean mIsNotConversationOverride;
private boolean mPkgAllowedAsConvo;
private boolean mHasSentValidMsg;
private boolean mAppDemotedFromConvo;
```

A notification is considered a conversation when:

- It has `MessagingStyle`.
- It has a valid shortcut.
- The NAS has not overridden it with `KEY_NOT_CONVERSATION`.
- The app has not been demoted from conversation status.

### 28.7.5 Conversation Channels

Each conversation can have its own derived channel. When a user customizes a
conversation's notification settings, the system creates a child channel
linked to the parent via `conversationId`:

```java
// frameworks/base/core/java/android/app/NotificationChannel.java
//   (getParentChannelId at line 1040, getConversationId at line 1048)
public @Nullable String getParentChannelId();   // the parent channel's ID
public @Nullable String getConversationId();     // the conversation shortcut ID
```

Both accessors return the *IDs* as strings, not channel objects. A conversation
channel is a real `NotificationChannel`. Its `parentChannelId` points at the
app's original channel. Its `conversationId` is the conversation's shortcut
ID. This allows per-conversation customization (different sound for different
contacts) without affecting the parent channel.

### 28.7.6 MessagingStyle Requirements

For optimal conversation display, `MessagingStyle` should include:

```java
Notification.MessagingStyle style = new Notification.MessagingStyle(sender)
    .setConversationTitle("Group Chat Name")
    .addMessage("Hello!", timestamp, sender)
    .setGroupConversation(true);  // for group chats
```

The `Person` objects must have:

- A name.
- Optionally an icon (avatar).
- Optionally a URI pointing to a contact.
- A unique key for identity tracking.

### 28.7.7 Conversation Priority Sections

In SystemUI, the notification shade divides notifications into sections:

#### Notification Shade Priority Sections

```mermaid
graph TD
    A[Notification Shade] --> B[Incoming / Heads-Up]
    A --> C[Priority Conversations]
    A --> D[Other Conversations]
    A --> E[Alerting Notifications]
    A --> F[Silent Notifications]
```

Priority conversations (those the user has marked as "priority" in settings)
appear above all other notifications. This is controlled by the
`NotificationSectionsManager` in SystemUI.

---

## 28.8 Bubble Notifications

### 28.8.1 Overview

Bubble notifications allow conversation notifications to float as circular
icons on the screen, expanding into a mini-window when tapped. The bubble
system spans three layers:

1. **NMS** -- `BubbleExtractor` determines eligibility.
2. **SystemUI** -- Bridges notification events to the shell bubble controller.
3. **WM Shell** -- `BubbleController` manages the bubble UI and task lifecycle.

### 28.8.2 Bubble Eligibility (BubbleExtractor)

The `BubbleExtractor` (a `NotificationSignalExtractor`) evaluates:

```java
// BubbleExtractor.java (line 86)
boolean notifCanPresentAsBubble = canPresentAsBubble(record)
        && !mActivityManager.isLowRamDevice()
        && record.isConversation()
        && record.getShortcutInfo() != null
        && !record.getNotification().isFgsOrUij();
```

Additional checks:

- `userEnabledBubbles` -- global setting.
- `appPreference` -- per-app bubble preference (NONE, SELECTED, ALL).
- Channel-level `getAllowBubbles()` setting.

The decision matrix:

| App Pref | Channel Pref | Result |
|----------|-------------|--------|
| ALL | ON or default | Allowed |
| ALL | OFF | Denied |
| SELECTED | ON | Allowed |
| SELECTED | OFF or default | Denied |
| NONE | any | Denied |

### 28.8.3 BubbleMetadata

Apps specify bubble behavior through `Notification.BubbleMetadata`:

```java
Notification.BubbleMetadata metadata = new Notification.BubbleMetadata.Builder(
        pendingIntent, icon)
    .setDesiredHeight(600)
    .setAutoExpandBubble(true)
    .setSuppressNotification(true)
    .build();
```

Key properties:

- `PendingIntent` -- the activity to launch inside the bubble.
- `Icon` -- the bubble icon.
- `desiredHeight` -- preferred expanded height.
- `autoExpandBubble` -- expand immediately on creation.
- `suppressNotification` -- hide from the shade (show only as bubble).

### 28.8.4 WM Shell BubbleController

The actual bubble UI lives in the WindowManager Shell module:

```
frameworks/base/libs/WindowManager/Shell/bubbles/src/com/android/wm/shell/bubbles/
```

Key classes:

| Class | Role |
|-------|------|
| `BubbleController.java` | Main coordinator |
| `BubbleData.java` | Data model for active bubbles |
| `Bubble.java` | Single bubble state |
| `BubbleExpandedView.java` | Expanded view with embedded task |
| `BubbleTaskView.kt` | Task view for the embedded activity |
| `BubblePositioner.java` | Position calculations |
| `BubbleDataRepository.kt` | Persistence |
| `BubbleStackViewManager.kt` | Stack UI management |
| `bar/BubbleBarLayerView.java` | Bubble bar for launcher integration (in the `bar/` subpackage) |

### 28.8.5 Bubble Lifecycle

```mermaid
stateDiagram-v2
    [*] --> NotificationPosted: NMS posts<br/>with BubbleMetadata
    NotificationPosted --> BubbleCreated: BubbleExtractor allows
    BubbleCreated --> Collapsed: addBubble
    Collapsed --> Expanded: tap bubble
    Expanded --> Collapsed: tap outside
    Collapsed --> Dismissed: drag to dismiss
    Expanded --> Dismissed: drag to dismiss
    Collapsed --> Overflow: max reached
    Overflow --> Collapsed: select from overflow
    Dismissed --> [*]
    NotificationPosted --> Denied: BubbleExtractor denies
    Denied --> ShadeOnly: shade only
```

### 28.8.6 Bubble-to-Task Mapping

Each expanded bubble hosts an embedded `Activity` in a task. `BubbleTaskView`
is a wrapper around the WM Shell `TaskView`
(`com.android.wm.shell.taskview.TaskView`). The WM Shell class hosts the bubble's
activity as a normal task. `ShellTaskOrganizer` reparents the task's
`SurfaceControl` into the expanded view's surface hierarchy. No virtual display
is involved:

```java
// BubbleExpandedView.java
// Creates a TaskView that hosts the bubble's activity as a real task;
// ShellTaskOrganizer reparents the task surface into the expanded view.
```

The bubble activity must:

- Be declared `resizeableActivity="true"`.
- Allow embedding.
- Have a valid `PendingIntent` that resolves to an activity.

### 28.8.7 Bubble Persistence

The `BubbleDataRepository` persists bubble state across reboots for ongoing
conversations. This allows bubbles to reappear after a device restart without
the app needing to re-post the notification.

### 28.8.8 Bubble Integration Flow

```mermaid
sequenceDiagram
    participant App
    participant NMS
    participant BubbleExtractor
    participant SystemUI
    participant BubbleController as WM Shell BubbleController

    App->>NMS: notify() with BubbleMetadata
    NMS->>BubbleExtractor: process(record)
    BubbleExtractor->>BubbleExtractor: Check eligibility
    BubbleExtractor->>NMS: setAllowBubble(true/false)
    NMS->>SystemUI: onNotificationPosted()
    SystemUI->>BubbleController: onEntryAdded(entry)
    BubbleController->>BubbleController: Create Bubble object
    BubbleController->>BubbleController: Add to BubbleData
    BubbleController->>BubbleController: Update stack UI

    Note over BubbleController: User taps bubble
    BubbleController->>BubbleController: Expand bubble
    BubbleController->>BubbleController: Launch activity in TaskView
```

---

## 28.9 Notification UI in SystemUI

### 28.9.1 Overview

SystemUI is the primary consumer of notification events. It implements a
`NotificationListenerService` that receives all notification posted, removed,
and ranking update callbacks. The notification shade, heads-up display, status
bar icons, and lock screen notifications are all rendered by SystemUI.

Key directories:

```
frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/
frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/
frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/
frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/collection/
```

### 28.9.2 The Notification Pipeline in SystemUI

SystemUI uses a modern notification pipeline (sometimes called "new pipeline"
or "notif pipeline") for processing notifications. Notifications flow from the
`NotificationListener` into `NotifCollection`. Then `ShadeListBuilder.buildList()`
(`frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/collection/ShadeListBuilder.java`,
lines 432-517) runs the filtering, grouping, sorting, and section-assignment
steps in order. Coordinators plug their filters, promoters, and comparators into
it. It then dispatches the finished list to the view layer:

#### SystemUI ShadeListBuilder Pipeline

```mermaid
graph TD
    A[NotificationListener] -->|StatusBarNotification| B[NotifCollection]
    B --> C[ShadeListBuilder.buildList]
    subgraph SLB["ShadeListBuilder stages (coordinators plug in)"]
        C --> D[Pre-group filtering]
        D --> E["Grouping & bundling"]
        E --> F[Promoting]
        F --> G["Section assignment + sorting"]
        G --> H[Finalize filtering]
    end
    H --> I[onRenderList]
    I --> J[NotificationStackScrollLayout]
```

### 28.9.3 NotificationStackScrollLayout

The `NotificationStackScrollLayout` is the main scrollable container for
notifications in the shade:

```java
// frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/
//   notification/stack/NotificationStackScrollLayout.java
public class NotificationStackScrollLayout extends ViewGroup {
    // Custom scrollable ViewGroup that handles:
    // - Notification expansion/collapse animation
    // - Swipe-to-dismiss gestures
    // - Overscroll effects
    // - Shade expansion tracking
    // - Section headers
    // - Grouped notification rendering
}
```

Its controller:

```java
// NotificationStackScrollLayoutController.java
// Bridges the view with the notification pipeline data
```

### 28.9.4 StackScrollAlgorithm

The `StackScrollAlgorithm` computes the position, scale, and alpha of each
notification row based on the current scroll position and shade expansion:

```java
// frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/
//   notification/stack/StackScrollAlgorithm.java
```

This algorithm handles:

- Stacking effect where partially-hidden notifications peek from behind.
- Smooth transitions during shade expansion.
- Gap calculations between sections.
- Rounded corner management for top and bottom items.

### 28.9.5 Notification Sections

Notifications are divided into sections (priority buckets):

```kotlin
// frameworks/base/packages/SystemUI/pods/notifications/stack/shared/src/api/
//   NotificationPriorityBucket.kt
```

The buckets, in `PriorityBucket.getAllInOrder()` order from top to bottom:

1. **Media controls** -- active media sessions.
2. **Top ongoing** -- prominent ongoing notifications.
3. **Heads-up** -- currently alerting notifications.
4. **Top unseen** -- important not-yet-seen notifications.
5. **Foreground service** -- ongoing FGS notifications.
6. **Highlights** -- rule-highlighted notifications.
7. **Priority people** -- conversations marked as priority.
8. **People** -- other conversations.
9. **Alerting** -- importance HIGH and DEFAULT.
10. **News** -- `BUCKET_NEWS` classification bundle.
11. **Social** -- `BUCKET_SOCIAL` classification bundle.
12. **Recs** -- `BUCKET_RECS` classification bundle.
13. **Promo** -- `BUCKET_PROMO` classification bundle.
14. **Silent** -- importance LOW and MIN.
15. **Dynamic bundle** -- assistant-created dynamic bundles.

### 28.9.6 Notification Row Views

Each notification is rendered as an `ExpandableNotificationRow`:

```
ExpandableNotificationRow
    |
    +-- NotificationContentView (collapsed)
    |       +-- RemoteViews rendered content
    |
    +-- NotificationContentView (expanded)
    |       +-- RemoteViews rendered content
    |
    +-- NotificationContentView (heads-up)
    |       +-- RemoteViews rendered content
    |
    +-- NotificationGuts (settings panel)
    |
    +-- NotificationChildrenContainer (for grouped notifications)
            +-- child ExpandableNotificationRows
```

### 28.9.7 Notification Styles and Templates

The `Notification.Style` subclasses produce different `RemoteViews` layouts:

| Style | Collapsed | Expanded | Heads-Up |
|-------|-----------|----------|----------|
| Default | Title + text | Same | Title + text |
| BigTextStyle | Title + text | Full text | Title + text |
| BigPictureStyle | Title + text | Large image | Title + text |
| InboxStyle | Title + text | Multi-line list | Title + text |
| MessagingStyle | Last message | Conversation history | Last message |
| MediaStyle | Title + text | Up to 5 actions | Title + text |
| CallStyle | Caller info | Call controls | Caller info |
| DecoratedCustomViewStyle | Custom view | Custom view | Custom view |

### 28.9.8 Heads-Up Notifications

Notifications with importance HIGH or above trigger heads-up display. The
heads-up manager handles:

- Display duration (typically 5 seconds).
- Multiple heads-up queueing.
- Touch interaction (expand, dismiss).
- Auto-dismiss on user interaction with the device.

Heads-up display is suppressed when:

- The notification shade is already expanded.
- DND suppresses the `SUPPRESSED_EFFECT_PEEK` effect.
- The app is in the foreground (configurable).
- The device is in "do not disturb" mode.

### 28.9.9 Lock Screen Notifications

On the lock screen, notification visibility is controlled by:

1. **Global setting**: Show all, hide sensitive, or show none.
2. **Per-channel visibility**: PUBLIC, PRIVATE, or SECRET.
3. **Work profile policy**: Admin can force-hide work notifications.

When content is hidden, the notification shows a generic "Contents hidden"
message. `DynamicPrivacyController` in SystemUI manages the transition
between public and private content as the user unlocks.

### 28.9.10 Notification Inflation

Notification `RemoteViews` are inflated asynchronously to avoid janking the
UI thread. The inflation process:

1. `RemoteViews` are extracted from the notification.
2. An async task inflates the views off the main thread.
3. The inflated views are applied to the `NotificationContentView`.
4. If inflation fails (e.g., custom view too large), a fallback minimal
   layout is shown.

Memory limits for custom views are enforced to prevent apps from causing OOM
in SystemUI:

```kotlin
// CustomViewMemorySizeExceededException.kt
// Thrown when a custom RemoteViews exceeds the memory limit
```

`NotificationCustomContentMemoryVerifier`
(`frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/NotificationCustomContentMemoryVerifier.kt`)
implements the check. After a custom view is inflated, `satisfiesMemoryLimits()`
walks the view hierarchy and sums the byte size of every `ImageView`'s drawable
(`computeViewHierarchyImageViewSize()`). Bitmaps count their
`allocationByteCount`. Other drawables are estimated as `width * height * 4`.
Two thresholds, both read from `config.xml`, govern the outcome:

| Threshold | Config integer | Default | Effect |
|-----------|----------------|---------|--------|
| Warn | `config_notificationWarnRemoteViewSizeBytes` | 2,000,000 (~2 MB) | Logs a warning; notification still posts |
| Strip | `config_notificationStripRemoteViewSizeBytes` | 5,000,000 (~5 MB) | Notification dropped for apps targeting SDK 37 (warning only otherwise; see SDK gate below) |

Android 17 (SDK 37) makes the strip threshold enforceable. For apps targeting
SDK 37 (`Build.VERSION_CODES.CINNAMON_BUN`) a custom view that exceeds the strip
limit causes the notification to be dropped. Apps targeting an earlier SDK only
get a logcat warning that the notification "WILL be dropped when targetSdk is set
to" SDK 37. The gate is the compatibility change
`CHECK_SIZE_OF_INFLATED_CUSTOM_VIEWS` (`@EnabledAfter(targetSdkVersion =
Build.VERSION_CODES.BAKLAVA)`,
`frameworks/base/packages/SystemUI/compat/src/com/android/systemui/compat/NotificationCustomContentCompat.java:35`),
checked per UID with `CompatChanges.isChangeEnabled(...)`. In Android 17 QPR2,
the former `notification_custom_view_uri_restriction` flag was removed.
`NotificationRowContentBinderImpl.kt:1485` now invokes
`NotificationCustomContentMemoryVerifier` unconditionally, so only the per-UID
target SDK gate governs enforcement.

### 28.9.11 Swipe to Dismiss

The `NotificationSwipeHelper` handles swipe gestures:

- Horizontal swipe dismisses the notification.
- The dismiss sends a `REASON_CANCEL` back to NMS.
- Grouped notifications can be dismissed individually or as a group.
- Ongoing and foreground service notifications resist dismissal.

### 28.9.12 Notification Shade Architecture Diagram

```mermaid
graph TB
    subgraph "SystemUI Process"
        NLS["NotificationListenerService<br/>Implementation"]
        PIPELINE[Notification Pipeline]
        SLB[ShadeListBuilder]
        NSSL[NotificationStackScrollLayout]
        SSA[StackScrollAlgorithm]
        SM[SectionsManager]
        ENR[ExpandableNotificationRow]
        NCV[NotificationContentView]
        HU[HeadsUpManager]
        BM[BubblesManager]
    end

    subgraph "system_server"
        NMS[NotificationManagerService]
    end

    NMS -->|Binder: onNotificationPosted| NLS
    NLS --> PIPELINE
    PIPELINE --> SLB
    SLB --> SM
    SM --> NSSL
    NSSL --> SSA
    NSSL --> ENR
    ENR --> NCV
    NSSL --> HU
    PIPELINE -->|BubbleCoordinator| BM
```

---

## 28.10 Notification Attention Effects

### 28.10.1 Overview

When a notification is posted, the system decides whether to play a sound,
vibrate the device, or flash the LED. This logic lives in
`NotificationAttentionHelper`:

Source: `frameworks/base/services/core/java/com/android/server/notification/NotificationAttentionHelper.java`

### 28.10.2 The buzzBeepBlink Decision

The `buzzBeepBlinkLocked()` method is the central decision point. It evaluates
many conditions:

1. **Is the notification intercepted by DND?** If intercepted, most effects
   are suppressed.
2. **Has the notification already alerted?** The `FLAG_ONLY_ALERT_ONCE` flag
   prevents re-alerting on updates.
3. **Is the notification in a group?** Group alert behavior can delegate
   alerting to the summary or children.
4. **What are the listener hints?** SystemUI can disable effects via
   `HINT_HOST_DISABLE_EFFECTS`.
5. **Is the phone in a call?** Call notifications may suppress other alerts.
6. **What is the importance?** Only HIGH and above trigger heads-up; only
   DEFAULT and above trigger sound.

### 28.10.3 Sound

Sound playback uses the `IRingtonePlayer` service:

```java
// NotificationAttentionHelper uses:
// - Channel's sound URI
// - Channel's audio attributes
// - System default notification sound as fallback
```

Sound is suppressed when:

- Importance is below DEFAULT.
- The notification has `FLAG_ONLY_ALERT_ONCE` and has already alerted.
- DND suppresses the notification.
- The screen is off and `SUPPRESSED_EFFECT_SCREEN_OFF` is active.
- A phone call is active and listener hints disable notification effects.

### 28.10.4 Vibration

Vibration follows a similar decision tree. The vibration pattern comes from
the `NotificationRecord`, which resolves it from the channel:

```java
// NotificationRecord.java (line 470)
private VibrationEffect getVibrationForChannel(
        NotificationChannel channel, VibratorHelper helper, boolean insistent) {
    if (!channel.shouldVibrate()) return null;

    // Priority: channel vibration effect > channel pattern > sound URI vibration > default
    final VibrationEffect vibration = channel.getVibrationEffect();
    if (vibration != null && helper.areEffectComponentsSupported(vibration)) {
        return vibration.applyRepeatingIndefinitely(insistent, /* loopDelayMs= */ 0);
    }

    final VibrationEffect vibrationFromPattern = VibratorHelper.createWaveformVibration(
            channel.getVibrationPattern(), insistent);
    if (vibrationFromPattern != null) return vibrationFromPattern;

    return helper.createDefaultVibration(insistent);
}
```

The `FLAG_INSISTENT` flag causes the vibration to repeat indefinitely until the
user acknowledges it. Under `notification_vibration_in_sound_uri` (`cp3a`,
`frameworks/base/services/core/java/com/android/server/notification/flags.aconfig:61`),
`VibratorHelper.createFallbackVibration()` (`:121`) and `createDefaultVibration()` (`:136`)
check the default ringtone URI. Both methods extract custom `VibrationEffect` patterns
from its `vibration_uri` parameter before falling back to hardcoded arrays.
`NotificationAttentionHelper.vibrate()` (`NotificationAttentionHelper.java:1133`) then logs
custom pattern playback through `mVibrationStatsWriter`.

### 28.10.5 LED

LED notification lights are controlled through the `LightsManager` service:

```java
// NotificationRecord.java (line 437)
private Light calculateLights() {
    if (mAsstLight != null) return mAsstLight;
    int channelLightColor = getChannel().getLightColor() != 0
            ? getChannel().getLightColor() : defaultLightColor;
    Light light = getChannel().shouldShowLights()
            ? new Light(channelLightColor, defaultLightOn, defaultLightOff) : null;
    // ... pre-channel legacy handling
}
```

Many modern devices no longer have LED indicators, but the API persists for
devices that do support them (and for custom ROM developers). For priority
notification lights, Android 17 QPR2 adds `favorites_incoming_call_lights`
(`NotificationAttentionHelper.java:1230`, `NotificationManagerService.java:11439, 12191`).
Together with `enable_incoming_call_light_colors` and `messaging_lights`, it
evaluates contact-colored lights even when contact affinity resolves
asynchronously.

### 28.10.6 Full-Screen Intent

Notifications with importance HIGH or MAX can include a full-screen intent:

```java
notification.setFullScreenIntent(pendingIntent, true /* highPriority */);
```

Full-screen intents launch an activity over the lock screen (e.g., for incoming
calls or alarms). The system may suppress the full-screen intent and show a
heads-up notification instead if the user is actively using the device.

Starting from Android 14, the `USE_FULL_SCREEN_INTENT` permission is required
and can be revoked by the user.

### 28.10.7 Attention Effects Flow

```mermaid
flowchart TD
    A[NotificationRecord posted] --> B{Intercepted by DND?}
    B -->|Yes| C[Check suppressed visual effects]
    B -->|No| D{Importance >= DEFAULT?}
    C --> E{SUPPRESSED_EFFECT_PEEK?}
    E -->|Yes| F[No heads-up]
    E -->|No| G[Allow heads-up]
    D -->|No| H[No sound/vibration]
    D -->|Yes| I{"FLAG_ONLY_ALERT_ONCE<br/>and already alerted?"}
    I -->|Yes| J[Skip sound/vibration]
    I -->|No| K{"Listener hints<br/>disable effects?"}
    K -->|Yes| L[Skip effects]
    K -->|No| M{Importance >= HIGH?}
    M -->|Yes| N[Heads-up + Sound + Vibrate]
    M -->|No| O[Sound + Vibrate only]
    N --> P{Channel has sound?}
    O --> P
    P -->|Yes| Q[Play sound via IRingtonePlayer]
    P -->|No| R[Skip sound]
    N --> S{Channel has vibration?}
    O --> S
    S -->|Yes| T[Vibrate via VibratorHelper]
    S -->|No| U[Skip vibration]
    A --> V{Channel has lights?}
    V -->|Yes| W[Flash LED via LightsManager]
    V -->|No| X[Skip LED]
```

---

## 28.11 Notification History and Persistence

### 28.11.1 Notification History

Android maintains a history of dismissed and canceled notifications:

```java
// NotificationManagerService.java (line 820)
private Archive mArchive;
```

The `Archive` class maintains a bounded ring buffer:

```java
// NotificationManagerService.java (line 904)
static class Archive {
    final SparseArray<Boolean> mEnabled;
    final int mBufferSize;
    final LinkedList<Pair<StatusBarNotification, Integer>> mBuffer;
}
```

When a notification is canceled, it is recorded in the archive:

```java
// cancelNotificationLocked (line 12587)
if (reason != REASON_CHANNEL_REMOVED) {
    mArchive.record(getSbnForArchive(r, reason), reason);
}
```

### 28.11.2 NotificationHistoryManager

Beyond the in-memory archive, `NotificationHistoryManager` provides persistent
history stored as per-day Protocol Buffer files on disk, written via
`AtomicFile` by `NotificationHistoryDatabase`:

```java
// frameworks/base/services/core/java/com/android/server/notification/
//   NotificationHistoryManager.java
//   NotificationHistoryDatabase.java
```

The history database stores:

- Package name
- Channel ID
- Notification title and text
- Icons (as bitmaps, with a cleanup job)
- Post time
- Conversation shortcut ID

The `NotificationHistoryJobService` runs periodic cleanup to remove old entries
and reclaim storage.

### 28.11.3 Policy File Persistence

NMS persists its configuration to an XML policy file:

```java
// NotificationManagerService.java (line 823)
private AtomicFile mPolicyFile;
```

The policy file contains:

- Zen mode configuration (DND rules, policies).
- Channel and group preferences (via `PreferencesHelper`).
- Enabled notification listeners.
- Enabled notification assistant.
- Enabled condition providers.
- Snoozed notification state.
- Lockscreen secure notification preference.

The file is loaded during boot:

```java
// NotificationManagerService.java (line 1467)
protected void loadPolicyFile() {
    synchronized (mPolicyFile) {
        // ... error handling elided
        infile = mPolicyFile.openRead();
        final TypedXmlPullParser parser = Xml.resolvePullParser(infile);
        readPolicyXml(parser, false /*forRestore*/, USER_ALL, null);
    }
}
```

### 28.11.4 Backup and Restore

Notification settings participate in Android's backup/restore framework. When
a user sets up a new device from backup:

1. The policy XML is restored.
2. Channel preferences are restored per-app.
3. DND rules are restored.
4. Listener and assistant permissions are restored.
5. Managed services are re-enabled.

The `NotificationBackupHelper` coordinates this process, and
`BackupRestoreEventLogger` tracks success/failure metrics.

---

## 28.12 Notification Snooze

### 28.12.1 Overview

Snoozing temporarily removes a notification and re-posts it after a delay.
The `SnoozeHelper` manages this:

```java
// frameworks/base/services/core/java/com/android/server/notification/
//   SnoozeHelper.java (class at line 63; constants at lines 66, 69)
public final class SnoozeHelper {
    static final int CONCURRENT_SNOOZE_LIMIT = 500;
    static final int MAX_STRING_LENGTH = 1000;
}
```

### 28.12.2 Snooze Mechanisms

There are two types of snooze:

1. **Duration-based**: The notification re-appears after a specified time.
2. **Criterion-based**: The notification re-appears when a condition is met
   (e.g., arriving at a location).

```java
// SnoozeHelper manages:
// - AlarmManager alarms for timed snooze
// - SnoozeContext for criterion-based snooze
// - Persistence across reboots via XML
```

### 28.12.3 Snooze during Enqueue

When a notification is enqueued, the system checks if it was previously snoozed:

```java
// EnqueueNotificationRunnable.enqueueNotification (line 11263)
final long snoozeAt = mSnoozeHelper.getSnoozeTimeForUnpostedNotification(
        r.getUser().getIdentifier(),
        r.getSbn().getPackageName(), r.getSbn().getKey());
if (snoozeAt > currentTime) {
    (new SnoozeNotificationRunnable(r.getSbn().getKey(),
            snoozeAt - currentTime, null)).snoozeLocked(r);
    return false;
}
```

This prevents a notification from appearing briefly before being re-snoozed.

### 28.12.4 Snooze Persistence

Snoozed notifications survive reboots. The `SnoozeHelper` persists state to XML:

```java
protected static final String XML_TAG_NAME = "snoozed-notifications";
```

On boot, the snoozed notification data is read from the policy file, and alarms
are re-scheduled for any still-pending snoozes.

---

## 28.13 Auto-Grouping and Force Grouping

### 28.13.1 Traditional Auto-Grouping

When an app posts multiple notifications without explicitly grouping them,
NMS auto-groups them under a synthetic group summary. The `GroupHelper` decides:

```java
// GroupHelper.java (line 79)
protected static final String AUTOGROUP_KEY = "ranker_group";
```

Auto-grouping triggers when a package has more than `AUTOGROUP_AT_COUNT_DEFAULT`
(2) ungrouped notifications.

### 28.13.2 Force Grouping (Android 16+)

Force grouping is a newer mechanism that aggressively bundles notifications.
It originally shipped behind the `notification_force_grouping` aconfig flag.
Since then the flag has been removed and the behavior is now unconditional.
Only a legacy log string in `GroupHelper` still mentions the flag:

```java
// GroupHelper.java (line 91)
protected static final String AGGREGATE_GROUP_KEY = "Aggregate_";
```

Force grouping:

- Groups sparse groups (packages with many small groups) into aggregate groups.
- Triggers when a package has more than
  `AUTOGROUP_SPARSE_GROUPS_AT_COUNT` (6) sparse groups.
- Uses a 3-second delay after posting/removing to let apps complete their
  group structure before regrouping (`AutogroupExtractor.java:54`, with legacy
  fallback at `NotificationManagerService.java:596`).

```java
// AutogroupExtractor.java (line 54) and NotificationManagerService.java (line 596)
static final long DELAY_FORCE_REGROUP_TIME = 3000;
```

### 28.13.3 Auto-Group Summary Properties

The auto-group summary inherits properties from its children:

```java
// GroupHelper.java (lines 84-89)
// Flags that all autogroup summaries have
protected static final int BASE_FLAGS =
        FLAG_AUTOGROUP_SUMMARY | FLAG_GROUP_SUMMARY | FLAG_LOCAL_ONLY;
// Flags that autogroup summaries inherits if all children have the flags
private static final int ALL_CHILDREN_FLAGS = FLAG_AUTO_CANCEL | FLAG_SILENT;
// Flags that autogroup summaries inherits if any child has them
private static final int ANY_CHILDREN_FLAGS = FLAG_ONGOING_EVENT | FLAG_NO_CLEAR;
```

(Android 17 added `FLAG_SILENT` to `ALL_CHILDREN_FLAGS`, so an auto-group summary
is silent only when every child notification is silent.)

### 28.13.4 Classification-Based Regrouping

When the NAS classifies notifications (as news, promotions, etc.), the system
may regroup them into classification-specific bundles. This is controlled by
the `notificationRegroupOnClassification` flag.

### 28.13.5 Grouping Decision Diagram

```mermaid
flowchart TD
    A[Notification posted] --> B{Has explicit group?}
    B -->|Yes| C[Use app's group]
    B -->|No| D{Force grouping enabled?}
    D -->|Yes| E{Package has >= 6 sparse groups?}
    E -->|Yes| F[Aggregate into force group]
    E -->|No| G{Package has >= 2 ungrouped notifs?}
    D -->|No| G
    G -->|Yes| H[Auto-group with ranker_group]
    G -->|No| I[Leave ungrouped]
    C --> J{App provides group summary?}
    J -->|Yes| K[Use app's summary]
    J -->|No| L{Auto-generate summary?}
    L -->|Yes| M[Create synthetic summary]
    L -->|No| N[Use first child as proxy]
```

---

## 28.14 Key Data Structures

### 28.14.1 Core Collections in NMS

```java
// NotificationManagerService.java (lines 788-801)

// The definitive list of all active notifications, sorted by rank
final ArrayList<NotificationRecord> mNotificationList;

// Fast lookup by key (pkg|uid|id|tag)
final ArrayMap<String, NotificationRecord> mNotificationsByKey;

// Notifications in the enqueue phase (not yet posted)
final ArrayList<NotificationRecord> mEnqueuedNotifications;

// Auto-bundled summary keys per userId per package/groupKey
final ArrayMap<Integer, ArrayMap<String, String>> mAutobundledSummaries;

// Group summary records by groupKey
final ArrayMap<String, NotificationRecord> mSummaryByGroupKey;
```

### 28.14.2 Notification Key Format

The notification key uniquely identifies a notification:

```
<userId>|<packageName>|<id>|<tag>|<uid>
```

For example: `0|com.example.app|1|null|10088`

### 28.14.3 Group Key Format

The group key uniquely identifies a notification group:

```
<userId>|<packageName>|g:<group>
```

If the notification has an explicit group set via `setGroup()`, the last
segment is `g:<group>`. If only a sort key was set, it is `c:<channelId>`
instead. When neither a group nor a sort key is present, the group key is the
notification key itself. Each notification is then its own group of one. An
`overrideGroupKey` -- for example an autogroup key -- takes precedence over
all of these.

### 28.14.4 The NotificationRecord Field Map

| Field | Source | Extractor | Used By |
|-------|--------|-----------|---------|
| `mChannel` | `PreferencesHelper` | `NotificationChannelExtractor` | Importance, sound, vibration |
| `mContactAffinity` | Contacts DB | `ValidateNotificationPeople` | DND filtering, ranking |
| `mIntercept` | DND policy | `ZenModeExtractor` | Listener dispatch |
| `mImportance` | Channel + system + assistant | `ImportanceExtractor` | Ranking, attention |
| `mPackagePriority` | Channel | `PriorityExtractor` | DND bypass |
| `mAllowBubble` | User + app + channel prefs | `BubbleExtractor` | Bubble presentation |
| `mShowBadge` | Channel | `BadgeExtractor` | App icon badge |
| `mPackageVisibility` | Channel | `VisibilityExtractor` | Lockscreen |
| `mCriticality` | System policy | `CriticalNotificationExtractor` | Top-of-shade placement |
| `mRankingScore` | NAS | `NotificationAdjustmentExtractor` | Ranking |
| `mUserSentiment` | NAS | `NotificationAdjustmentExtractor` | Smart actions |
| `mShortcutInfo` | `ShortcutHelper` | Post processing | Conversations, bubbles |
| `mSuppressedVisualEffects` | DND policy | `ZenModeExtractor` | Attention effects |

---

## 28.15 Complete Extractor Pipeline Reference

The following table documents every signal extractor, its dependencies, and
the fields it modifies on `NotificationRecord`:

| # | Extractor | Depends On | Modifies | May Defer |
|---|-----------|------------|----------|-----------|
| 1 | `NotificationChannelExtractor` | None | `mChannel` | No |
| 2 | `CriticalNotificationExtractor` | None | `mCriticality` | No |
| 3 | `NotificationAdjustmentExtractor` | Channel | `mImportance`, `mRankingScore`, `mUserSentiment`, smart actions/replies, classification | No |
| 4 | `BubbleExtractor` | Channel, Adjustment | `mAllowBubble` | No |
| 5 | `ValidateNotificationPeople` | Adjustment (for people overrides) | `mContactAffinity`, `mPeopleOverride`, phone numbers | Yes (async contact lookup) |
| 6 | `PriorityExtractor` | Channel | `mPackagePriority` | No |
| 7 | `ZenModeExtractor` (`com.android.server.modes`) | Priority | `mIntercept`, `mSuppressedVisualEffects` | No |
| 8 | `ImportanceExtractor` | Channel, System, Assistant, Rules | `mImportance` (final) | No |
| 9 | `AutogroupExtractor` | Importance | Auto-group adjustment | Yes (3s regroup delay) |
| 10 | `VisibilityExtractor` | Importance | `mPackageVisibility` | No |
| 11 | `BadgeExtractor` | ZenMode | `mShowBadge` | No |

---

## 28.16 Notification Flags Reference

Values are from `frameworks/base/core/java/android/app/Notification.java`
(lines 641-799 in Android 17).

| Flag | Value | Description |
|------|-------|-------------|
| `FLAG_SHOW_LIGHTS` | 0x00000001 | Legacy: request LED |
| `FLAG_ONGOING_EVENT` | 0x00000002 | Cannot be cleared by user |
| `FLAG_INSISTENT` | 0x00000004 | Repeat sound/vibration until acknowledged |
| `FLAG_ONLY_ALERT_ONCE` | 0x00000008 | Alert only on first post, not updates |
| `FLAG_AUTO_CANCEL` | 0x00000010 | Cancel on tap |
| `FLAG_NO_CLEAR` | 0x00000020 | Cannot be cleared by "Clear all" |
| `FLAG_FOREGROUND_SERVICE` | 0x00000040 | Associated with a foreground service |
| `FLAG_HIGH_PRIORITY` | 0x00000080 | Legacy: high priority (use importance instead) |
| `FLAG_LOCAL_ONLY` | 0x00000100 | Do not bridge to remote devices |
| `FLAG_GROUP_SUMMARY` | 0x00000200 | This is a group summary |
| `FLAG_AUTOGROUP_SUMMARY` | 0x00000400 | System-generated group summary |
| `FLAG_CAN_COLORIZE` | 0x00000800 | May colorize its background (e.g. media) |
| `FLAG_BUBBLE` | 0x00001000 | Eligible for bubble presentation |
| `FLAG_NO_DISMISS` | 0x00002000 | Cannot be dismissed at all |
| `FLAG_FSI_REQUESTED_BUT_DENIED` | 0x00004000 | Full-screen intent was requested but denied |
| `FLAG_USER_INITIATED_JOB` | 0x00008000 | Associated with a user-initiated job |
| `FLAG_LIFETIME_EXTENDED_BY_DIRECT_REPLY` | 0x00010000 | Kept alive after user reply |
| `FLAG_SILENT` | 0x00020000 | Forced silent (no sound/vibration); `1 << 17` |
| `FLAG_PROMOTED_ONGOING` | 0x00040000 | Promoted ongoing (rich ongoing); set by system |
| `FLAG_COMPUTER_CONTROL` | 0x00080000 | Associated with a Computer Control session; system-only (Android 17) |

Two of these values shifted in recent releases, so they are easy to get wrong.
`FLAG_LIFETIME_EXTENDED_BY_DIRECT_REPLY` is `0x00010000`. `FLAG_SILENT` is
`0x00020000` (`1 << 17`). `FLAG_PROMOTED_ONGOING` is `0x00040000`.

The last
two flags are set only by the system. `FLAG_PROMOTED_ONGOING` marks a rich
ongoing notification (section 28.20). `FLAG_COMPUTER_CONTROL` (new in Android
17) marks a notification tied to a Computer Control session. Applications cannot
set either flag directly.

---

## 28.17 Cancel Reason Constants

| Constant | Value | Description |
|----------|-------|-------------|
| `REASON_CLICK` | 1 | User tapped the notification |
| `REASON_CANCEL` | 2 | User swiped to dismiss |
| `REASON_CANCEL_ALL` | 3 | User tapped "Clear all" |
| `REASON_ERROR` | 4 | Notification was invalid |
| `REASON_PACKAGE_CHANGED` | 5 | Package was updated |
| `REASON_USER_STOPPED` | 6 | User was stopped |
| `REASON_PACKAGE_BANNED` | 7 | Package notifications disabled |
| `REASON_APP_CANCEL` | 8 | App called `cancel()` |
| `REASON_APP_CANCEL_ALL` | 9 | App called `cancelAll()` |
| `REASON_LISTENER_CANCEL` | 10 | Listener cancelled the notification |
| `REASON_LISTENER_CANCEL_ALL` | 11 | Listener cancelled all |
| `REASON_GROUP_SUMMARY_CANCELED` | 12 | Group summary removed |
| `REASON_GROUP_OPTIMIZATION` | 13 | Regrouping optimization |
| `REASON_PACKAGE_SUSPENDED` | 14 | Package was suspended |
| `REASON_PROFILE_TURNED_OFF` | 15 | User profile turned off |
| `REASON_UNAUTOBUNDLED` | 16 | Removed from auto-bundle |
| `REASON_CHANNEL_BANNED` | 17 | Channel importance set to NONE |
| `REASON_SNOOZED` | 18 | User snoozed the notification |
| `REASON_TIMEOUT` | 19 | TTL expired |
| `REASON_CHANNEL_REMOVED` | 20 | Channel was deleted |
| `REASON_CLEAR_DATA` | 21 | App data was cleared |
| `REASON_ASSISTANT_CANCEL` | 22 | NAS cancelled the notification |
| `REASON_LOCKDOWN` | 23 | Device entered lockdown mode |
| `REASON_BUNDLE_DISMISSED` | 24 | Bundle was dismissed |

---

## 28.18 Importance Level Behavioral Matrix

| Importance | Sound | Vibration | Heads-Up | Status Bar Icon | Shade | Badge | Full-Screen Intent |
|-----------|-------|-----------|----------|----------------|-------|-------|-------------------|
| NONE (0) | No | No | No | No | No | No | No |
| MIN (1) | No | No | No | No | Yes (collapsed) | No | No |
| LOW (2) | No | No | No | Yes | Yes | Yes | No |
| DEFAULT (3) | Yes | Yes | No | Yes | Yes | Yes | No |
| HIGH (4) | Yes | Yes | Yes | Yes | Yes | Yes | If granted |
| MAX (5) | Yes | Yes | Yes | Yes | Yes | Yes | Yes |

Notes:

- Vibration follows the system vibration setting and channel configuration.
- Heads-up may be suppressed by DND, listener hints, or active shade expansion.
- Full-screen intent requires the `USE_FULL_SCREEN_INTENT` permission on
  Android 14+.
- Badge visibility also depends on the launcher implementation.

---

## 28.19 Evolution of the Notification System

| Android Version | Key Changes |
|----------------|-------------|
| 1.0 (API 1) | Basic notifications with icon, title, text |
| 3.0 (API 11) | `Notification.Builder` introduced |
| 4.1 (API 16) | Expandable notifications, `BigTextStyle`, `InboxStyle` |
| 4.3 (API 18) | `NotificationListenerService` API |
| 5.0 (API 21) | Heads-up notifications, lockscreen notifications, `CATEGORY_*`, visibility |
| 7.0 (API 24) | Inline reply, bundled notifications, `MessagingStyle` |
| 8.0 (API 26) | **Notification Channels** (mandatory), notification dots, snooze |
| 9.0 (API 28) | `MessagingStyle` improvements, `Person` class |
| 10 (API 29) | Bubble notifications, `ZenPolicy`, conversation shortcuts |
| 11 (API 30) | Conversation section in shade, conversation channels, notification history |
| 12 (API 31) | Custom notification styles restricted, notification trampoline blocked |
| 13 (API 33) | `POST_NOTIFICATIONS` runtime permission |
| 14 (API 34) | `USE_FULL_SCREEN_INTENT` permission, FGS type requirements |
| 15 (API 35) | Implicit zen rules, `ZenDeviceEffects`, sensitive content redaction |
| 16 (API 36) | Force grouping, notification classification, AI summarization |
| 17 (API 37) | Rich ongoing notifications (`ProgressStyle`, `FLAG_PROMOTED_ONGOING`), polite notifications, contextual modes + system notification rules, expanded `Adjustment` keys, Computer Control notification flag |
| 17 QPR2 (SDK 37.2) | Direct ashmem scaling + `BitmapCache`, hardware-decoded URI icons, `RemoteViews` bitmap offloading, `AutogroupExtractor`, `ContextualModeManagerService`, SystemUI tri-state status bar icons, Notification Intelligence settings, `ManagedServices` zombie-callback protection |

---

## 28.20 Rich Ongoing Notifications (Android 17)

### 28.20.1 Overview

Android 17 promotes "rich ongoing notifications" (RONs) from a flagged
experiment to a first-class surface. A RON is an ongoing notification that the
system can *promote* out of the regular shade. The system can move it onto more
prominent surfaces: the status bar chip, the always-on display (AOD), and the
lock screen. The
feature is guarded by the `api_rich_ongoing` flag:

```
// frameworks/base/core/java/android/app/notification.aconfig (lines 21-26)
flag {
  name: "api_rich_ongoing"
  is_exported: true
  namespace: "systemui"
  description: "[RONs] Guards new RON-related APIs, including Notification.ProgressStyle"
  bug: "337261753"
}
```

### 28.20.2 ProgressStyle

The headline new API is `Notification.ProgressStyle`, a style for trackable
progress such as a rideshare pickup or a food-delivery order. Unlike the old
`Builder.setProgress(max, progress, indeterminate)` call, `ProgressStyle` models
the progress bar as a list of colored *segments* with optional *points* along
the track:

```java
// frameworks/base/core/java/android/app/Notification.java
//   (ProgressStyle class at line 13859)
Notification.ProgressStyle style = new Notification.ProgressStyle()
        .addProgressSegment(new Notification.ProgressStyle.Segment(560)
                .setColor(Color.GREEN))
        .addProgressSegment(new Notification.ProgressStyle.Segment(440)
                .setColor(Color.LTGRAY))
        .addProgressPoint(new Notification.ProgressStyle.Point(560)
                .setColor(Color.YELLOW))
        .setProgress(300)
        .setProgressTrackerIcon(Icon.createWithResource(ctx, R.drawable.ic_car));
```

The public surface of `ProgressStyle` includes `setProgressSegments()` /
`addProgressSegment()`, `setProgressPoints()` / `addProgressPoint()`,
`setProgress()`, `setProgressIndeterminate()`, `setStyledByProgress()`, and the
tracker/start/end icon setters. Internal limits cap the model at
`MAX_PROGRESS_SEGMENT_LIMIT = 10` segments and `MAX_PROGRESS_POINT_LIMIT = 4`
points. Note the javadoc warning: the extras set by `Builder.setProgress()` are
*overridden* by the style, so the two progress APIs are not combined.

### 28.20.3 Requesting Promotion

An app asks for promotion by calling `Builder.setRequestPromotedOngoing(true)`,
which stores the `EXTRA_REQUEST_PROMOTED_ONGOING` extra:

```java
// frameworks/base/core/java/android/app/Notification.java (lines 1866, 6057)
public static final String EXTRA_REQUEST_PROMOTED_ONGOING = "android.requestPromotedOngoing";

public Builder setRequestPromotedOngoing(boolean requestPromotedOngoing) {
    getExtras().putBoolean(EXTRA_REQUEST_PROMOTED_ONGOING, requestPromotedOngoing);
    return this;
}
```

The request is only a request. The system decides whether to actually set
`FLAG_PROMOTED_ONGOING` (value `0x00040000`; see section 28.16) using
`hasPromotableCharacteristics()`:

```java
// frameworks/base/core/java/android/app/Notification.java (line 3756)
public boolean hasPromotableCharacteristics() {
    return isRequestPromotedOngoing()
            && isOngoingEvent()
            && hasTitle()
            && hasPromotableStyle()
            && !isGroupSummary()
            && !containsCustomViews()
            && !isColorizedRequested()
            && !isBridged();
}
```

A notification therefore qualifies for promotion only if all of these hold.
It requested promotion. It is an ongoing event. It has a title.
It uses a
promotable style (no style at all, or `BigTextStyle`, `CallStyle`,
`ProgressStyle`, or `MetricStyle`). Note that `hasPromotableStyle()` also
returns true when `getNotificationStyle()` is null.

It is not a group summary.
It has no custom `RemoteViews`. It is not colorized, and it is not bridged from
another device. Even when these hold, user and
channel preferences can still deny promotion, which is why
`hasPromotableCharacteristics()` is documented as necessary but not sufficient.

### 28.20.4 The Promoted-Notification Rule

System surfaces drive promotion through a reserved notification rule rather than
ad hoc checks. `NotificationRule.RESERVED_ID_PROMOTED` (id 201) is the OS-owned
rule that "highlights promoted notifications"; `RESERVED_ID_PRIORITY_CONVERSATIONS`
(202) covers priority conversations. These reserved IDs are defined in
`frameworks/base/core/java/android/app/NotificationRule.java` (lines 84-100) and
tie the rich-ongoing feature into the contextual-rules engine described next.

### 28.20.5 Semantic Color Annotations

Live Updates can tag spans of notification text with a *meaning* rather than a raw
color. The system then chooses a palette that survives theming and
accessibility transforms. `Notification.createSemanticStyleAnnotation(int)`
(`frameworks/base/core/java/android/app/Notification.java:1077`, gated by the
`api_notification_semantic_style` flag) returns a text `Annotation` carrying one of
five semantic roles:

| Constant | Value | Meaning |
|----------|-------|---------|
| `SEMANTIC_STYLE_UNSPECIFIED` | 0 | no semantic role |
| `SEMANTIC_STYLE_INFO` | 1 | neutral informational (blue) |
| `SEMANTIC_STYLE_SAFE` | 2 | safe / success (green) |
| `SEMANTIC_STYLE_CAUTION` | 3 | caution / physical hazard (orange) |
| `SEMANTIC_STYLE_DANGER` | 4 | danger / stop (red) |

(Constants at `Notification.java:1005`-1047.) An app wraps text in a
`SpannableStringBuilder` that carries these annotations. The app names the
*role* and not an RGB value. So the platform maps each role to a palette that
stays legible under Material You theming, dark mode, and high-contrast
accessibility settings. It pairs naturally with the `ProgressStyle` rich-ongoing
template (Section 28.20.2). A navigation or safety Live Update can render
"DANGER" red and "SAFE" green consistently across every device surface.

---

## 28.21 Notification Rules and Contextual Modes (Android 17)

### 28.21.1 Overview

Android 17 introduces a system-managed *notification rule* framework. It lets
the user (and reserved system/assistant owners) change how a notification is
presented, based on contextual conditions. The framework is guarded by the
`nm_contextual_display_launch` flag, described as "Changes notification
appearance based on user created rules":

```
// frameworks/base/core/java/android/app/notification.aconfig (lines 85-91)
flag {
  name: "nm_contextual_display_launch"
  namespace: "notifications"
  is_exported: true
  description: "Enables contextual display of notifications"
  bug: "438704204"
}
```

### 28.21.2 NotificationRule

A `NotificationRule` is a parcelable rule object exposed under the flag:

```java
// frameworks/base/core/java/android/app/NotificationRule.java (line 74)
@SystemApi
@FlaggedApi(Flags.FLAG_NM_CONTEXTUAL_DISPLAY_LAUNCH)
public final class NotificationRule implements Parcelable {
    public static final int RESERVED_ID_PROMOTED = 201;
    public static final int RESERVED_ID_PRIORITY_CONVERSATIONS = 202;
    public static final int RESERVED_ID_STATIC_BUNDLES = 203;
    public static final int RESERVED_ID_IMPORTANT_NOTIFICATIONS = 204;
    // ...
}
```

Each rule carries:

- **Filters** (`getFilters()`): a list of `Filter` objects. A notification
  matches the rule if it matches *any* filter (logical OR); within one filter,
  all conditions must hold (logical AND). Filters can match included/excluded
  packages, contact and conversation levels, categories, shortcut IDs, and
  keywords.
- **Conditions** (`getConditions()`): time-of-day and location conditions that
  gate when the rule is active.
- **An Action** (`getAction()`): what to do with matching notifications. It
  can override the sound, set a light color, allow the notification to break
  through contextual modes, or route it into a dynamic bundle.
- **Identity**: an integer id plus an `editIntentAction`. User-owned rules use
  ids 100-200. Ids 201-204 are reserved for the OS and the notification
  assistant. Settings uses it to deep-link into the rule's
  editor.

Rules are fully persisted and participate in backup and restore, so a user's
custom rules survive reboots and device migration.

### 28.21.3 ContextualMode

The DND side of this work is `ContextualMode`, the public class that represents
a contextually-activated mode:

```java
// frameworks/base/core/java/android/app/modes/ContextualMode.java (line 44)
@FlaggedApi(Flags.FLAG_ENABLE_DND_SYNC)
public final class ContextualMode implements Parcelable {
    public String getId();
    public int getType();
    public int getState();
}
```

A contextual mode is a generalization of the older `AutomaticZenRule`. Each mode
has an id, a type, and an activation state. Notifications can be granted
permission to "break through" specific modes.

### 28.21.4 Breakthrough and the New Adjustment Keys

The notification assistant influences rules and modes through the new
`Adjustment` keys added in Android 17 (see section 28.4.5). The key ones for
contextual display are:

| Key | Type | Effect |
|-----|------|--------|
| `KEY_NOTIFICATION_RULES` | List of rule IDs | Rules this notification currently matches |
| `KEY_MODE_BREAKTHROUGH_LIST` | List of mode IDs | Modes this notification may bypass |
| `KEY_BREAKTHROUGH_ALL_MODES` | Boolean | Bypass every active mode |
| `KEY_SOUND` | Uri | Sound/vibration to play if applied before the notification alerts |
| `KEY_LIGHT` | ColorInt | Notification light color to flash |
| `KEY_HIGHLIGHT` | Boolean | Whether the notification should be highlighted |
| `KEY_DYNAMIC_BUNDLE` | DynamicBundle | Dynamic bundle to add the notification to |

These keys are declared in
`frameworks/base/core/java/android/service/notification/Adjustment.java`
(lines 250-297) and are all annotated `@FlaggedApi(FLAG_NM_CONTEXTUAL_DISPLAY_LAUNCH)`.
A contextual key becomes unsupported, for example when its feature flag is
turned off. Then NMS undoes the adjustment, so a stale suggestion does not keep
affecting the notification.

### 28.21.5 Rules Pipeline Diagram

```mermaid
flowchart TD
    A["Notification enqueued"] --> B["NAS evaluates rules<br/>+ contextual modes"]
    B --> C{"Matches a NotificationRule?"}
    C -->|"No"| D["Normal ranking + display"]
    C -->|"Yes"| E["Emit Adjustment<br/>(KEY_NOTIFICATION_RULES, etc.)"]
    E --> F{"Action type?"}
    F -->|"Sound / Light / Highlight"| G["Override attention effects"]
    F -->|"Mode breakthrough"| H["Allow bypass of contextual modes"]
    F -->|"Dynamic bundle"| I["Route into dynamic bundle"]
    G --> D
    H --> D
    I --> D
```

---

## 28.22 Polite Notifications (Android 17)

### 28.22.1 Overview

Polite notifications make a stream of notifications progressively quieter so a
burst of alerts does not repeatedly blast the user at full volume. The logic is
implemented inside `NotificationAttentionHelper` as a `PolitenessStrategy`:

```java
// frameworks/base/services/core/java/com/android/server/notification/
//   NotificationAttentionHelper.java (line 1738)
abstract static class PolitenessStrategy {
    static final int POLITE_STATE_DEFAULT = 0;  // full attention
    static final int POLITE_STATE_POLITE = 1;   // reduced volume
    static final int POLITE_STATE_MUTED = 2;    // no sound/vibration
    // ...
}
```

A notification in `POLITE_STATE_POLITE` alerts at a reduced volume, while
`POLITE_STATE_MUTED` suppresses the sound and vibration entirely. The attention
helper consults `getPolitenessState(record)` while deciding whether to buzz,
beep, or blink (section 28.10).

### 28.22.2 Strategies

`NotificationAttentionHelper` builds its strategy in `createPolitenessStrategy()`
(line 406). Two concrete strategies exist:

- **`StrategyPerApp`** (line 1921): tracks politeness per app (and per channel),
  so a chatty app is muted independently of others.
- **`StrategyAvalanche`** (line 1982): wraps the per-app strategy and adds
  cross-app "avalanche" handling. When the device detects an avalanche of
  notifications (for example after reconnecting from airplane mode), it applies a
  shared `cross_app_common_key`. This lets the whole burst be calmed together, rather than
  each app independently.

The avalanche timeout and the polite/muted volume levels are configurable; the
strategy is selected at construction time based on device configuration.

### 28.22.3 Graduation in Android 17 and QPR2

Polite notifications originally shipped behind several flags. Android 17 r1
removed the sub-flags `polite_notifications_attn_update` and
`cross_app_polite_notifications`, and Android 17 QPR2 removed the top-level
`polite_notifications` flag as well. `NotificationAttentionHelper` now creates
`mStrategy = createPolitenessStrategy()` unconditionally (`line 377`).

---

## 28.23 AI Summarization (Android 17)

### 28.23.1 Overview

Android 17 lets the Notification Assistant Service summarize notifications --
collapsing a long thread or a verbose alert into a short, AI-generated summary.
The capability is guarded by the `nm_summarization` flag ("Allows the NAS to
summarize notifications") and delivered through the `KEY_SUMMARIZATION`
adjustment key:

```
// frameworks/base/core/java/android/app/notification.aconfig (lines 100-106)
flag {
  name: "nm_summarization"
  namespace: "systemui"
  description: "Allows the NAS to summarize notifications"
  bug: "390417189"
  is_exported: true
}
```

### 28.23.2 The Summarization Adjustment

The assistant attaches a summary by emitting an `Adjustment` with
`Adjustment.KEY_SUMMARIZATION`:

```java
// frameworks/base/core/java/android/service/notification/Adjustment.java (line 243)
public static final String KEY_SUMMARIZATION = "key_summarization";
```

`KEY_SUMMARIZATION` is one of the keys allowed by default
(`DEFAULT_ALLOWED_ADJUSTMENTS`, section 28.4.5), so a privileged NAS can emit it
without extra opt-in. On the SystemUI side a `SummarizationDecorator` renders the
summary. The changeset notes that summaries may be up to five lines tall. It
also includes onboarding for the feature on first use. A companion `nm_summarization_all`
flag extends summarization to a broader set of notifications.

### 28.23.3 Computer Control Notifications

Android 17 also adds `FLAG_COMPUTER_CONTROL` (value `0x00080000`) on
`Notification`, set by the system when a notification is associated with a
Computer Control session:

```java
// frameworks/base/core/java/android/app/Notification.java (line 799)
/** @hide */
public static final int FLAG_COMPUTER_CONTROL = 0x00080000;
```

The flag is internal, so applications cannot set it directly. It lets the
shade and downstream surfaces recognize notifications produced on behalf of a
Computer Control session. So these notifications can be presented and audited
consistently.

---

## 28.24 Android 17 QPR2 Updates (SDK 37.2)

Android 17 QPR2 (`android-17.0.0_r2`, SDK `37.2` / `CINNAMON_BUN_2`) adds
memory optimizations for notification bitmaps and URI icons. It ships tri-state
status bar notification icons and a unified Notification Intelligence settings
hub. The release also introduces a flag-gated automotive Magic Cue integration
(enabled in `trunk_staging`, off in `cp4a`).

### 28.24.1 Direct Ashmem Scaling and Hardware-Decoded URI Icons

Before sending a notification across Binder, `NotificationManager` calls
`notification.reduceImageSizes(mContext)` (`NotificationManager.java:984`). In
Android 17 QPR2, the `scale_bitmap_directly_to_ashmem` flag graduated and was
removed. `Notification.reduceImageSizes()` (`Notification.java:8753`) calls
`Icon.scaleDownToAshmem()` (`Icon.java:789`) on `mSmallIcon`, bridged app icons,
`mLargeIcon`, bubble icons, and action icons. It also invokes
`RemoteViews.reduceImageSizes()` (`RemoteViews.java:536`) and recurses into
`publicVersion`. Separately, `Notification.Builder.build()`
(`Notification.java:8480-8485`) invokes `mStyle.reduceImageSizes(mContext)`
before `mN.reduceImageSizes(mContext)` to scale style icons. When
`notifications_reduce_image_sizes_put_extras` (`notification.aconfig:439`) is
enabled, both paths write downscaled icons back into `extras`.

`Icon.scaleDownIfNecessary()` (`Icon.java:1404-1429`) delegates direct ashmem
scaling and conversion to `BitmapCache` (`frameworks/base/graphics/java/android/graphics/BitmapCache.java:54`).
`BitmapCache.getShared()` (`BitmapCache.java:172, 184`) caches weak-referenced
ashmem bitmaps in a 16-entry `LruCache` when `cache_ashmem_bitmaps`
(`framework_graphics.aconfig:64`) is enabled. Reusing the same source bitmap across
notifications avoids duplicate ashmem allocations.

For URI-backed icons and `RemoteViews` bitmaps, Android 17 QPR2 adds hardware
decoding and disk offloading:

- **Allocator hints and URI downscaling:** `Icon` adds
  `setAllocatorHint(@ImageDecoder.Allocator)` (`Icon.java:1185`, flag
  `icon_allocator_hint`) and downscaling hints for `TYPE_URI` and `TYPE_DATA`
  icons (`downscale_uri_icons` and `scale_type_data_icons` in
  `framework_graphics.aconfig:57, 77`). `decodeBitmapWithPostscaling()`
  (`Icon.java:621-646`) passes the target size and allocator hint to
  `ImageDecoder`.
- **RemoteViews bitmap offloading:** When `notification_remoteview_bitmap_offloading`
  (`frameworks/base/core/java/android/service/notification/flags.aconfig:102`) is
  enabled, `NotificationManagerService` calls
  `notification.offloadRemoteViewBitmaps()` (`NotificationManagerService.java:10324`,
  `Notification.java:3423`). `RemoteViews.ImageCache.offloadBitmaps()`
  (`RemoteViews.java:2629`) offloads `TYPE_BITMAP` and `TYPE_ADAPTIVE_BITMAP`
  entries (`RemoteViews.java:2634-2635`) to disk URIs via `BitmapOffloadInternal`.
  It tags each replacement URI `Icon` with `ImageDecoder.ALLOCATOR_HARDWARE`
  (`RemoteViews.java:2641`).
- **SystemUI hardware decoding:** `NotifRemoteViewsFactoryContainerImpl`
  (`NotifRemoteViewsFactoryContainer.kt:50-54`) registers
  `NotificationImageViewFactory` (`NotificationImageViewFactory.kt:29`) when
  centralized image loading is off and `notification_row_hardware_uri_decoding`
  is enabled. That flag
  (`frameworks/base/packages/SystemUI/aconfig/notifications.aconfig:130-137`)
  is disabled by default (not enabled in `cp4a` or `trunk_staging`). When active,
  the factory instantiates `NotificationRowImageView`
  (`NotificationRowImageView.kt:34`), which sets `ALLOCATOR_HARDWARE` on URI
  icons (`NotificationRowImageView.kt:47, 58, 70, 81`) to decode into GPU memory.

#### Ashmem Scaling and Hardware URI Decoding Pipeline

```mermaid
flowchart LR
    subgraph "Path 1: Standard and Style Icons (Ashmem)"
        APP1["App Builder / NotificationManager<br/>Style and Notification reduceImageSizes()"] -->|"Icon.scaleDownToAshmem()"| BC["BitmapCache.getShared()<br/>(ashmem LruCache)"]
        BC -->|"Binder IPC"| NMS1["NotificationManagerService"]
        NMS1 -->|"StatusBarNotification"| SYSUI1["SystemUI Standard Icons<br/>(shared ashmem bitmaps)"]
    end

    subgraph "Path 2: RemoteViews Bitmaps and URI Icons (Disk Offload + GPU Decode)"
        APP2["App Notification.reduceImageSizes()<br/>RemoteViews.reduceImageSizes()"] -->|"Binder IPC"| NMS2["NotificationManagerService<br/>offloadRemoteViewBitmaps()"]
        NMS2 -->|"ImageCache.offloadBitmaps()<br/>TYPE_BITMAP / TYPE_ADAPTIVE_BITMAP"| DISK["BitmapOffloadInternal<br/>(disk URI + ALLOCATOR_HARDWARE)"]
        DISK -->|"RemoteViews ImageView"| ROW["SystemUI NotificationRowImageView<br/>(flag-gated factory)"]
        ROW -->|"Icon.decodeBitmapWithPostscaling()"| GPU["ImageDecoder<br/>ALLOCATOR_HARDWARE (GPU memory)"]
    end
```

### 28.24.2 SystemUI Tri-State Status Bar Notification Icons

Android 17 QPR2 replaces the boolean silent-icon status bar toggle with a
three-state setting, gated by `android.app.Flags.statusBarSettings()`
(`frameworks/base/core/java/android/app/statusbar.aconfig:46`). The state lives
in `Settings.Secure.NOTIFICATION_ICONS_STATUS` (`Settings.java:12553`):

| Constant | Value | Behavior |
|----------|-------|----------|
| `NOTIFICATION_ICONS_SHOW_ALL` | 0 | Show all notification icons |
| `NOTIFICATION_ICONS_HIDE_SILENT` | 1 | Hide silent icons (default) |
| `NOTIFICATION_ICONS_SHOW_NONE` | 2 | Show no notification icons |

Three layers coordinate this setting:

1. **Server migration and compatibility:** On user unlock,
   `NotificationManagerService.migrateStatusBarIconSettingsForUser()`
   (`NotificationManagerService.java:3937`) migrates the legacy
   `PreferencesHelper.shouldHideSilentStatusIcons()` boolean into
   `NOTIFICATION_ICONS_STATUS`. `SettingsObserver` (`:2882-2892`) maps both
   `HIDE_SILENT` and `SHOW_NONE` to `onStatusBarIconsBehaviorChanged(true)` for
   older listeners. `shouldHideSilentStatusIcons()` and
   `setHideSilentStatusIcons()` (`:4957-5012`) preserve backward compatibility.
2. **SystemUI domain flow:** `NotificationListenerSettingsRepository`
   (`NotificationListenerSettingsRepository.kt:54-70`) maps
   `NOTIFICATION_ICONS_STATUS` to `NotificationClutterModel` (`ShowAll`,
   `HideSilent`, or `ShowNone` in `NotificationClutterModel.kt:19-24`).
   `StatusBarNotificationIconsInteractor` (`NotificationIconsInteractor.kt:244-260`)
   consumes that flow and returns `flowOf(emptySet())` for `ShowNone`.
3. **Settings UI:** `NotificationIconsPreferenceController`
   (`NotificationIconsPreferenceController.java:36`) and Catalyst screen
   `StatusBarSettingsNotificationApiScreen` (`StatusBarSettingsNotificationApiScreen.kt:35`,
   preference key `"prf_notification_icons_status"`) expose the three radio
   choices. Both honor `DevicePolicyManager.LOCK_TASK_FEATURE_NOTIFICATIONS`
   enterprise restrictions.

### 28.24.3 Notification Intelligence Settings (`Settings`)

Android 17 QPR2 organizes the AI-assisted notification controls into a unified
Settings hub under `IntelligencePreferenceFragment`
(`packages/apps/Settings/src/com/android/settings/notification/IntelligencePreferenceFragment.java:34`),
backed by `R.xml.notification_intelligence_settings` and gated by
`nm_contextual_display_launch`:

- **Master assistant switch:** `IntelligenceMainSwitchPreferenceController`
  (`IntelligenceMainSwitchPreferenceController.java:35`) toggles the active
  Notification Assistant Service (`setNotificationAssistantGranted()`).
- **Sub-pages:** The hub (`notification_intelligence_settings.xml`) links to
  summarization (`IntelligenceSummarizationPreferenceController`) and polite
  notifications cooldown (`CooldownPreferenceController`). When
  `highlights_section_ui` is off (as in `cp4a`),
  `IntelligenceBundlePreferenceController` (`notification_intelligence_settings.xml:61`)
  links bundled notifications to `BundlePreferenceFragment`. When
  `highlights_section_ui` is enabled (`trunk_staging`),
  `OrganizerLinkPreferenceController` routes to
  `IntelligenceOrganizerPreferenceFragment` (`notification_organizer_settings.xml:53`),
  which nests `SystemHighlightPreferenceFragment` and
  `IntelligenceBundlePreferenceFragment`.
- **System highlights exclusions:** `SystemHighlightPreferenceFragment`
  (`SystemHighlightPreferenceFragment.java:37`) attaches
  `AdjustmentExcludedAppsPreferenceController` with `KEY_NOTIFICATION_RULES` so
  users can exclude individual apps from rule-based highlighting.

### 28.24.4 Cross-Reference: Automotive `CarNotification` Magic Cue

In Android Automotive OS (`packages/apps/Car/Notification`), Android 17 QPR2
adds proactive **Magic Cue** smart actions and smart replies generated by the
Auto Context Engine (ACE) / AutoUnderstander. The feature is gated behind
`com.android.systemui.car.magic_cue`
(`packages/apps/Car/SystemUI/aconfig/carsystemui.aconfig:98`), which is enabled
in `trunk_staging` but off in `cp4a`.

- **Ranking updates:** `CarNotificationListener` (`CarNotificationListener.java:171, 216-261`)
  attaches the `Ranking` object to each `AlertEntry` on post. On
  `onNotificationRankingUpdate()`, it detects changes in `Ranking.getSmartActions()`
  or `getSmartReplies()` and forwards updates to
  `CarHeadsUpNotificationManager.onNotificationRankingUpdate()`
  (`CarHeadsUpNotificationManager.java:1018`) to rebind the topmost heads-up
  card.
- **Payload parsing and UI binding:** `MagicCueParser` (`MagicCueParser.kt:27`)
  decodes JSON payloads from action `android.extra.CONTENT_DESCRIPTION` extras or
  reply strings into `MagicCueData.SmartAction` or `MagicCueData.SmartReply`
  (`MagicCueData.kt:24`). `CarNotificationActionsView.bindMagicCueSuggestions()`
  (`CarNotificationActionsView.java:384`) renders prompt and detail pills while
  preserving active interaction state across in-place ranking updates.

### 28.24.5 Additional Pipeline and Lifecycle Hardening

- **User-aware policy access grants:** `NotificationManager.setNotificationPolicyAccessGranted()`
  (`NotificationManager.java:2288`) routes grants with the caller's user ID when
  `set_notification_policy_access_granted_user_aware`
  (`android/service/notification/flags.aconfig:109`) is enabled.
- **Multi-user multi-display (MUMD) toast routing:** `NotificationManagerService`
  (`NotificationManagerService.java:4568-4602, 4717`) validates user visibility on
  target displays with `mUmInternal.isUserVisible(userId, displayId)` and cleans
  up toasts in `onDisplayRemoveSystemDecorations()` (`:9489`).

### 28.24.6 Status Bar Agent Task API (`android.agenticon`)

To surface active assistant tasks without flooding the notification shade, Android adds
the `android.agenticon` API package (`frameworks/base/core/java/android/agenticon/`) and
corresponding `StatusBarManager` entry points. Four parcelables and matching `.aidl` stubs
define the protocol:

- `AgentTaskState.aidl` (`AgentTaskState.java:43-120`): Holds the persistent monochrome or
  animated status bar `Icon`, accessibility content description, animation loop flags, and
  optional activity `PendingIntent` click action.
- `AgentTaskEvent.aidl` (`AgentTaskEvent.java:59-120`): Carries a transient status bar
  announcement with text, background icon, up to one leading icon, and up to three
  trailing icons.
- `AgentTaskUpdate.aidl` (`AgentTaskUpdate.java:48-100`): Bundles an optional
  `AgentTaskState` and `AgentTaskEvent` in a single `setAgentTask()` request.
- `AgentTaskOutcome.aidl` (`AgentTaskOutcome.java:30-100`): Reports `isStateChanged()` and
  `isEventShown()` flags back to the caller.

Assistants interact through `StatusBarManager.setAgentTask()` (`StatusBarManager.java:1925-1935`),
`canSetAgentTask()` (`:1972`), `isAgentTaskFeatureSupported()` (`:1991`),
`isAgentTaskLaunchSupported()` (`:2014`), and `getAgentStateScreenLocation()`
(`:2029-2030, 2047`). `IStatusBarService.aidl:19-21` imports `AgentTaskUpdate`,
`IAgentStateScreenLocationCallback`, and `IAgentTaskCallback`
(`frameworks/base/core/java/com/android/internal/statusbar/IAgentTaskCallback.aidl:22-25`).

On the server side, `StatusBarManagerService.setAgentTask()`
(`StatusBarManagerService.java:2795-2846`) verifies caller package ownership and checks
icon URI permissions. It requires `RoleManager.ROLE_ASSISTANT`, an
`ACTION_AGENT_TASK_MAIN` activity, and an active
`Settings.Secure.STATUS_BAR_AGENT_ICON_ENABLED` setting before forwarding to `IStatusBar`.
Notifications can also suppress duplicate indicators via
`Notification.FLAG_AGENT_TASK_INTERACTION_HIDE_STATUS_BAR_ICON` and
`FLAG_AGENT_TASK_INTERACTION_HIDE_VISUAL_ALERTS` (`Notification.java:807-818`).

The public `android.app.status_bar_agent_icon` flag (`statusbar.aconfig:31`) has no
enabled release override yet. Its companion flag `status_bar_agent_icon_egress`
(`statusbar.aconfig:39`) is `ENABLED` (`READ_WRITE`) in `trunk_staging`. It gates
`StatusBarManagerService.notePccAppEgress()` (`:895-900`) to notify SystemUI of
Protected Compute Core (PCC) egress events when `isAgentTaskFeatureSupported()` is true.

### 28.24.7 Animated and Automation Notification UI

SystemUI introduces flag-gated visual treatments for automated and animated notification
surfaces across three flags in `frameworks/base/core/java/android/app/notification.aconfig`:

- **Automation UI (`enable_automation_notification_ui`):** Declared at
  `notification.aconfig:289` (`ENABLED` and `READ_ONLY` in `cp3a` and `trunk_staging`)
  and wrapped by `AutomationNotificationUi.isEnabled` (`AutomationNotificationUi.kt:36`).
  `NotificationUiEligibilityCheckerImpl.eligibleForAnimatedBackgroundUi()`
  (`NotificationUiEligibilityCheckerImpl.kt:27-39`) grants animated background eligibility
  only when `AutomationNotificationUi.isEnabled` is true and the notification sets
  `Notification.FLAG_COMPUTER_CONTROL` for a Computer Control session.
- **Animated notification UI (`enable_animated_notification_ui`):** Declared at
  `notification.aconfig:282` (`ENABLED` and `READ_ONLY` in `cp4a` and `trunk_staging`)
  and wrapped by `AnimatedNotificationUi.isEnabled` (`AnimatedNotificationUi.kt:36`). It
  requires both `Flags.enableAnimatedNotificationUi()` and `AutomationNotificationUi.isEnabled`.
- **Animated action API (`notification_is_animated_action_api`):** Declared at
  `notification.aconfig:125` (`ENABLED` and `READ_ONLY` in `cp4a` and `trunk_staging`),
  exposing `@FlaggedApi` `Notification.Action.EXTRA_IS_ANIMATED` (`"android.extra.IS_ANIMATED"`,
  `Notification.java:2188`). `NotificationActionFactory` (`NotificationActionFactory.java:120`)
  tags generated actions with this extra. `NotificationInfo.java:453` adds
  `KEY_CONTEXTUAL_ACTIONS` during adjustment inspection, and
  `NotificationManagerService.onNotificationActionClick()` (`:1700-1720`) logs
  `isAnimatedAction` to `NotificationRecordLogger`.

### 28.24.8 Listener Freezing, Sound-URI Vibration, and HSU Notification Rules

Three additional server and SystemUI changes refine listener lifecycle, haptics, and
Headless System User (HSU) behavior:

- **Freezing idle `NotificationListenerService` processes:** As shown in Section 28.6.3,
  `NotificationManagerService.NotificationListeners.getBindFlags()`
  (`NotificationManagerService.java:15428`) adds `BIND_ALLOW_FREEZE` when
  `allow_freezing_idle_nls` (`cp4a`, `READ_ONLY`) is active.
- **Sound-URI vibration extraction:** `VibratorHelper` (`VibratorHelper.java:121, 136`)
  and `NotificationAttentionHelper` (`NotificationAttentionHelper.java:1133`) extend the
  channel path in Section 28.10.4. Under `notification_vibration_in_sound_uri` (`cp3a`,
  `READ_ONLY`), they parse vibration effects from the default ringtone URI and log
  playback telemetry.
- **HSU notification disable and telemetry rules:** Two multiuser flags,
  `android.multiuser.hsu_disable_notifications` and `hsu_allowlist_notifications`
  (`frameworks/base/core/java/android/content/pm/multiuser.aconfig:264-275`), are
  `ENABLED` (`READ_ONLY`) in `cp3a`. `NotifCoordinators.kt:116` attaches
  `HsuCoordinator` (`HsuCoordinator.kt:38-86`) whenever either flag is active. On the
  headless system user, `HsuCoordinator`'s pre-group filter drops notifications when
  `hsuDisableNotifications()` is true. When `hsuAllowlistNotifications()` is true, it logs
  `STATUS_DISALLOWED_FEATURE_DISABLED` (`-3`) or `STATUS_ALLOWED_DISABLED_MODE` (`2`) via
  `NotificationManager.logHsuNotificationPostStatus()` (`NotificationManager.java:3778`,
  `NotificationManagerService.java:8484`). Note that `hsu_allowlist_notifications` performs
  logging only while a separate flag handles the allowlist (`HsuCoordinator.kt:68`), and
  `NotificationListViewModel.kt:286` hides the shade footer under `hsuDisableNotifications()`.

---

## 28.25 Try It

### 28.25.1 Inspecting Active Notifications via ADB

Dump the current notification state:

```bash
adb shell dumpsys notification
```

This produces extensive output including:

- All active notifications with their keys, channels, and importance.
- Ranking information.
- Listener state.
- DND configuration.
- Snooze state.

To see just the notification list:

```bash
adb shell dumpsys notification --noredact | grep -A 5 "NotificationRecord"
```

### 28.25.2 Dumping Notification Channels

Channels appear in the full notification dump (there is no `channels`
subcommand -- unrecognized arguments are silently ignored):

```bash
adb shell dumpsys notification
```

Or filter to a specific package:

```bash
adb shell dumpsys notification --package com.example.myapp
```

### 28.25.3 Inspecting Do Not Disturb State

```bash
adb shell dumpsys notification zen
```

Or through the settings command:

```bash
adb shell settings get global zen_mode
# 0 = off, 1 = priority, 2 = total silence, 3 = alarms
```

### 28.25.4 Using the Notification Shell Command

NMS includes a shell command interface:

```bash
# Post a test notification
adb shell cmd notification post -t "Test" "tag" "Hello from shell"

# Snooze a notification
adb shell cmd notification snooze --for 60000 <key>

# Unsnooze a notification
adb shell cmd notification unsnooze <key>
```

Source: `frameworks/base/services/core/java/com/android/server/notification/NotificationShellCmd.java`

### 28.25.5 Posting a Notification from Code

```java
// Minimal notification with a channel
NotificationChannel channel = new NotificationChannel(
        "demo_channel",
        "Demo Channel",
        NotificationManager.IMPORTANCE_DEFAULT);
NotificationManager nm = getSystemService(NotificationManager.class);
nm.createNotificationChannel(channel);

Notification notification = new Notification.Builder(this, "demo_channel")
        .setSmallIcon(R.drawable.ic_notification)
        .setContentTitle("Hello")
        .setContentText("This is a test notification")
        .setAutoCancel(true)
        .build();
nm.notify(1, notification);
```

### 28.25.6 Posting a Conversation Notification

```java
// 1. Create a sharing shortcut
ShortcutInfo shortcut = new ShortcutInfo.Builder(context, "contact_jane")
        .setLongLived(true)
        .setShortLabel("Jane")
        .setPerson(new Person.Builder()
                .setName("Jane")
                .setKey("jane_key")
                .build())
        .setIntent(new Intent(Intent.ACTION_DEFAULT))
        .build();
ShortcutManager sm = getSystemService(ShortcutManager.class);
sm.addDynamicShortcuts(List.of(shortcut));

// 2. Create channel
NotificationChannel channel = new NotificationChannel(
        "messages", "Messages", NotificationManager.IMPORTANCE_HIGH);
nm.createNotificationChannel(channel);

// 3. Build conversation notification
Person sender = new Person.Builder()
        .setName("Jane")
        .setKey("jane_key")
        .setIcon(Icon.createWithResource(context, R.drawable.avatar_jane))
        .build();

Notification.MessagingStyle style = new Notification.MessagingStyle(me)
        .addMessage("Hey, are you free tonight?", System.currentTimeMillis(), sender);

Notification notification = new Notification.Builder(this, "messages")
        .setSmallIcon(R.drawable.ic_message)
        .setShortcutId("contact_jane")
        .setStyle(style)
        .setCategory(Notification.CATEGORY_MESSAGE)
        .build();
nm.notify(100, notification);
```

### 28.25.7 Creating a Bubble Notification

```java
// Build upon the conversation notification above
Intent bubbleIntent = new Intent(context, ChatActivity.class)
        .putExtra("contact", "jane");
PendingIntent bubblePendingIntent = PendingIntent.getActivity(
        context, 0, bubbleIntent,
        PendingIntent.FLAG_MUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);

Notification.BubbleMetadata bubble = new Notification.BubbleMetadata.Builder(
        bubblePendingIntent,
        Icon.createWithResource(context, R.drawable.avatar_jane))
    .setDesiredHeight(600)
    .setAutoExpandBubble(false)
    .setSuppressNotification(false)
    .build();

Notification notification = new Notification.Builder(this, "messages")
        .setSmallIcon(R.drawable.ic_message)
        .setShortcutId("contact_jane")
        .setStyle(style)
        .setBubbleMetadata(bubble)
        .build();
nm.notify(100, notification);
```

### 28.25.8 Implementing a NotificationListenerService

```java
public class MyNotificationListener extends NotificationListenerService {

    @Override
    public void onNotificationPosted(StatusBarNotification sbn) {
        Log.d("NLS", "Posted: " + sbn.getKey()
                + " pkg=" + sbn.getPackageName()
                + " title=" + sbn.getNotification().extras
                        .getString(Notification.EXTRA_TITLE));
    }

    @Override
    public void onNotificationRemoved(StatusBarNotification sbn,
            RankingMap rankingMap, int reason) {
        Log.d("NLS", "Removed: " + sbn.getKey() + " reason=" + reason);
    }

    @Override
    public void onNotificationRankingUpdate(RankingMap rankingMap) {
        Log.d("NLS", "Ranking update received");
    }
}
```

AndroidManifest.xml:
```xml
<service
    android:name=".MyNotificationListener"
    android:permission="android.permission.BIND_NOTIFICATION_LISTENER_SERVICE"
    android:exported="true">
    <intent-filter>
        <action android:name=
            "android.service.notification.NotificationListenerService" />
    </intent-filter>
</service>
```

The user must manually enable the listener in **Settings > Notifications >
Notification access**.

### 28.25.9 Programmatically Managing DND

```java
NotificationManager nm = getSystemService(NotificationManager.class);

// Check if the app has DND access
if (nm.isNotificationPolicyAccessGranted()) {
    // Set DND to priority-only
    nm.setInterruptionFilter(
            NotificationManager.INTERRUPTION_FILTER_PRIORITY);

    // Configure DND policy
    NotificationManager.Policy policy = new NotificationManager.Policy(
            NotificationManager.Policy.PRIORITY_CATEGORY_CALLS
                | NotificationManager.Policy.PRIORITY_CATEGORY_MESSAGES,
            NotificationManager.Policy.PRIORITY_SENDERS_CONTACTS,
            NotificationManager.Policy.PRIORITY_SENDERS_CONTACTS);
    nm.setNotificationPolicy(policy);
}
```

### 28.25.10 Tracing the Notification Pipeline

Enable verbose logging for the notification service:

```bash
adb shell setprop log.tag.NotificationService VERBOSE
adb shell setprop log.tag.NotificationRecord DEBUG
adb shell setprop log.tag.ZenModeHelper DEBUG
adb shell setprop log.tag.NotifAttentionHelper DEBUG
adb shell setprop log.tag.RankingHelper DEBUG
```

Then monitor with:

```bash
adb logcat -s NotificationService NotificationRecord ZenModeHelper \
    NotifAttentionHelper RankingHelper
```

### 28.25.11 Inspecting Notification History

Android 11+ stores notification history. It appears in the standard dump
(there is no `history` argument):

```bash
adb shell dumpsys notification
```

Or via the Settings UI: **Settings > Notifications > Notification history**.

### 28.25.12 Testing Snooze Behavior

```bash
# Snooze a notification for 60 seconds
adb shell cmd notification snooze --for 60000 "0|com.example.app|1|null|10088"

# List snoozed notifications (a cmd subcommand, not a dumpsys argument)
adb shell cmd notification snoozed
```

### 28.25.13 Debugging Bubble Issues

```bash
# Check if bubbles are enabled (the global key is deprecated;
# the setting moved to secure settings)
adb shell settings get secure notification_bubbles

# Check per-app bubble preference
adb shell dumpsys notification | grep -A 3 "bubble"

# Enable bubble logging
adb shell setprop log.tag.BubbleExtractor DEBUG
adb shell setprop log.tag.Bubbles DEBUG
```

### 28.25.14 Observing Attention Effects

To debug why a notification does or does not make sound/vibrate:

```bash
adb shell setprop log.tag.NotifAttentionHelper VERBOSE
adb logcat -s NotifAttentionHelper
```

The attention helper logs detailed reasons for its buzz-beep-blink decisions,
including DND suppression, listener hints, and "alert once" flags.

### 28.25.15 Notification Architecture Exploration Script

```bash
#!/bin/bash
# Explore the notification subsystem source structure
NOTIF_DIR="frameworks/base/services/core/java/com/android/server/notification"
MODES_DIR="frameworks/base/services/core/java/com/android/server/modes"

echo "=== Core Service Files ==="
wc -l $NOTIF_DIR/NotificationManagerService.java
wc -l $NOTIF_DIR/NotificationRecord.java
wc -l $NOTIF_DIR/PreferencesHelper.java
wc -l $MODES_DIR/ZenModeHelper.java
wc -l $NOTIF_DIR/RankingHelper.java

echo ""
echo "=== Signal Extractors ==="
grep -l "implements NotificationSignalExtractor" $NOTIF_DIR/*.java $MODES_DIR/*.java

echo ""
echo "=== All Files ==="
ls $NOTIF_DIR/*.java | wc -l
echo "files in the notification server package"
```

### 28.25.16 Summary of Key Source Files

| File | Role |
|------|------|
| `NotificationManagerService.java` | Central service |
| `NotificationRecord.java` | Server-side notification wrapper |
| `PreferencesHelper.java` | Channel and group storage |
| `ZenModeHelper.java` | DND state machine |
| `ZenModeFiltering.java` | DND intercept decisions |
| `RankingHelper.java` | Signal extraction orchestrator |
| `NotificationAttentionHelper.java` | Sound, vibration, LED, polite strategy |
| `GroupHelper.java` | Auto-grouping / force-grouping logic |
| `SnoozeHelper.java` | Snooze state management |
| `ShortcutHelper.java` | Conversation shortcut queries |
| `ManagedServices.java` | Listener/assistant lifecycle |
| `ValidateNotificationPeople.java` | Contact resolution |
| `BubbleExtractor.java` | Bubble eligibility |
| `ImportanceExtractor.java` | Importance calculation |
| `ZenModeExtractor.java` | DND intercept signal |
| `NotificationShellCmd.java` | ADB shell interface |
| `NotificationStackScrollLayout.java` | SystemUI shade container |
| `BubbleController.java` | WM Shell bubble management |

---

### 28.25.17 Monitoring Auto-Grouping

Auto-grouping bundles notifications from the same package when there are too
many individual groups. To observe this:

```bash
adb shell setprop log.tag.GroupHelper DEBUG
adb logcat -s GroupHelper
```

Auto-grouping triggers when a package has more than
`AUTOGROUP_SPARSE_GROUPS_AT_COUNT` (6) sparse groups each with fewer than 3
children. The auto-group summary uses the key `"ranker_group"` (or an
aggregate group key with the prefix `"Aggregate_"` when force grouping is
active).

### 28.25.18 Verifying Channel Configuration

To verify that your app's notification channels are correctly configured,
inspect the per-package section of the notification dump (there is no
`cmd notification list_channels` subcommand):

```bash
# Dump notification state filtered to a package; channels appear
# in the PreferencesHelper section
adb shell dumpsys notification --package com.google.android.gm
```

You can also check channel importance directly:

```bash
adb shell dumpsys notification | grep -A 10 "com.your.package"
```

### 28.25.19 Testing the Full Pipeline with a Custom Extractor

While the signal extractor pipeline is not extensible by third-party apps, you
can modify the configuration for testing purposes on an eng build:

```xml
<!-- Modify frameworks/base/core/res/res/values/config.xml -->
<string-array name="config_notificationSignalExtractors">
    <!-- Add your custom extractor here -->
    <item>com.android.server.notification.NotificationChannelExtractor</item>
    <!-- ... existing extractors ... -->
    <item>com.example.MyCustomExtractor</item>
</string-array>
```

Your custom extractor must implement `NotificationSignalExtractor` and live in
the `system_server` classpath.

### 28.25.20 Foreground Service Notification Constraints

Foreground service (FGS) notifications have special constraints:

```bash
# Check FGS notification flags
adb shell dumpsys notification | grep "FLAG_FOREGROUND_SERVICE"
```

Key behaviors:

- FGS notifications get `FLAG_NO_CLEAR` (set in `PostNotificationRunnable`,
  NotificationManagerService.java lines 11525-11527). So "Clear all" skips
  them, and they cannot be swiped away on the lock screen. But the user
  can still dismiss them individually when the device is unlocked. Only
  `FLAG_NO_DISMISS` makes a notification truly undismissable.
- If the channel importance is MIN or NONE, it is silently elevated to LOW
  (unless the user has locked the channel's importance). So the notification
  is always at least visible. The FGS start itself is not rejected.
- FGS notifications cannot be canceled by the app while the service runs.

### 28.25.21 Notification Permission (Android 13+)

Since Android 13 (API 33), posting notifications requires the
`POST_NOTIFICATIONS` runtime permission. The `PermissionHelper` tracks this:

```bash
# Check if a package has notification permission (the permission table
# is part of the standard dump; there is no "permissions" argument)
adb shell dumpsys notification | grep -A 2 "com.your.package"
```

Apps targeting API 33+ must request this permission at runtime. Pre-existing
apps (upgraded from older API levels) get the permission granted automatically
if they had existing notification channels.

---

## Summary

The Android notification system is a deeply layered pipeline that transforms a
simple `notify()` call into a carefully ranked, policy-filtered, attention-managed
user experience. The key architectural insights from this chapter:

1. **NotificationManagerService** is the central hub. It is one of the largest
   classes in the framework. It coordinates permission checks, channel lookups,
   signal extraction, ranking, DND filtering, attention effects, and listener
   dispatch.

2. **The signal extractor pipeline** provides a modular, extensible architecture.
   Each extractor writes a specific signal onto the `NotificationRecord`. The system can
   be extended by adding new extractors to the XML configuration.

3. **Notification channels** shift control to users. Once created, channel settings
   are user-owned, and apps cannot programmatically override them.

4. **Do Not Disturb** is not a single switch but a rule engine. Multiple
   `AutomaticZenRule` objects can be active simultaneously, each with its own
   `ZenPolicy`. The `ZenModeHelper` consolidates them into a single effective
   policy.

5. **Conversation notifications** receive first-class treatment through
   `MessagingStyle` + sharing shortcuts + `Person` data, enabling features like
   priority sections and bubbles.

6. **Bubbles** bridge the notification system and the window manager. Eligibility
   is determined in NMS, but the UI lifecycle is managed by WM Shell's
   `BubbleController`.

7. **SystemUI's notification pipeline** transforms raw `StatusBarNotification`
   objects into a rendered shade through a series of coordinators, filters,
   sorters, and the `NotificationStackScrollLayout`.

8. **The threading model** is carefully designed. Binder calls arrive on the
   Binder pool. Processing happens on the handler thread under `mNotificationLock`.
   Ranking reconsideration runs on a separate thread. This prevents the
   notification system from blocking the main thread or causing deadlocks.

9. **Auto-grouping** and **force grouping** ensure a clean notification shade
   even when apps do not properly group their notifications. The `GroupHelper`
   handles both traditional auto-grouping (2+ ungrouped notifications) and
   aggressive force-grouping (6+ sparse groups).

10. **Attention effects** (sound, vibration, LED, heads-up) are determined by
    a complex decision tree in `NotificationAttentionHelper`. The tree considers
    importance, DND state, listener hints, group alert behavior, and the
    `FLAG_ONLY_ALERT_ONCE` flag.

11. **Notification history** is maintained at two levels. An in-memory ring
    buffer archive serves `getHistoricalNotifications()`. Persistent per-day
    Protocol Buffer files serve the Settings notification history UI.

12. **Android 17 adds four new surfaces.** Rich ongoing notifications
    (`Notification.ProgressStyle` and the system-set `FLAG_PROMOTED_ONGOING`)
    promote trackable ongoing notifications to the status bar, AOD, and lock
    screen. Polite notifications (`PolitenessStrategy` in
    `NotificationAttentionHelper`) are now unconditional and progressively quiet
    bursts of alerts. The notification-rules and contextual-mode framework
    (`NotificationRule`, `ContextualMode`, and `ContextualModeManagerService`)
    lets users and the assistant change presentation based on context. AI
    summarization (`KEY_SUMMARIZATION`) collapses verbose notifications, and
    `FLAG_COMPUTER_CONTROL` marks notifications from a Computer Control session.

13. **Android 17 QPR2 refines memory, status bar, and automotive surfaces.**
    `Notification` and `Icon` add direct ashmem scaling (`BitmapCache`) and
    hardware-decoded URI icons. SystemUI adds tri-state status bar notification
    icons (`NOTIFICATION_ICONS_STATUS`), animated/automation Computer Control
    treatments, and HSU notification filtering. `android.agenticon` adds status
    bar agent task indicators, and Settings adds Notification Intelligence.
    `CarNotification` adds Magic Cue smart suggestions, while
    `NotificationManagerService` adds idle NLS freezing and sound-URI vibration lookup.

## Source File Index

For quick reference, the complete set of source files discussed in this chapter:

**Server-side (system_server):**
```
frameworks/base/services/core/java/com/android/server/notification/
    NotificationManagerService.java        -- Central service
    NotificationRecord.java               -- Server-side notification wrapper
    PreferencesHelper.java                -- Channel and group storage
    RankingHelper.java                    -- Signal extraction orchestrator
    RankingConfig.java                    -- Ranking configuration interface
    RankingHandler.java                   -- Ranking thread handler
    NotificationAttentionHelper.java      -- Sound, vibration, LED
    GroupHelper.java                      -- Auto-grouping
    AutogroupExtractor.java               -- Signal-pipeline auto-grouping (Android 17 QPR2)
    SnoozeHelper.java                     -- Snooze management
    ShortcutHelper.java                   -- Conversation shortcuts
    ManagedServices.java                  -- Listener/assistant lifecycle
    ValidateNotificationPeople.java       -- Contact resolution
    NotificationSignalExtractor.java      -- Extractor interface
    NotificationChannelExtractor.java     -- Channel resolution
    NotificationAdjustmentExtractor.java  -- NAS adjustments
    BubbleExtractor.java                  -- Bubble eligibility
    ImportanceExtractor.java              -- Importance calculation
    PriorityExtractor.java                -- Priority extraction
    VisibilityExtractor.java              -- Lockscreen visibility
    BadgeExtractor.java                   -- App badge control
    CriticalNotificationExtractor.java    -- Critical notification detection
    NotificationTimeComparator.java       -- Time-based sorting
    GlobalSortKeyComparator.java          -- Final sort by global key
    NotificationShellCmd.java             -- ADB shell interface
    NotificationHistoryManager.java       -- Persistent history
    NotificationHistoryDatabase.java      -- Proto-file history storage
    NotificationUsageStats.java           -- Usage statistics
    NotificationBackupHelper.java         -- Backup/restore
    PermissionHelper.java                 -- POST_NOTIFICATIONS permission
    AlertRateLimiter.java                 -- Rate limiting
    TimeToLiveHelper.java                 -- TTL management
    VibratorHelper.java                   -- Vibration effect creation
    flags.aconfig                         -- Server notification flags

frameworks/base/services/core/java/com/android/server/modes/
    ContextualModeManagerService.java     -- Centralized modes service (Android 17 QPR2)
    ZenModeHelper.java                    -- DND state machine
    ZenModeFiltering.java                 -- DND intercept logic
    ZenModeConditions.java                -- DND rule conditions
    ZenModeExtractor.java                 -- DND signal extractor
    ZenModeEventLogger.java               -- DND metrics
    ConditionProviders.java               -- DND condition providers
```

**SDK API and Graphics (app-side):**
```
frameworks/base/core/java/android/app/
    Notification.java                     -- Notification data model (ProgressStyle, RON flags)
    NotificationManager.java              -- Public API
    NotificationChannel.java              -- Channel configuration
    NotificationChannelGroup.java         -- Channel grouping
    NotificationRule.java                 -- System notification rules (Android 17)
    StatusBarManager.java                 -- Agent task status bar API
    INotificationManager.aidl             -- Binder interface
    notification.aconfig                  -- Notification feature flags
    statusbar.aconfig                     -- Status bar settings and agent icon flags
    modes/ContextualMode.java             -- Contextual DND mode (Android 17)

frameworks/base/core/java/android/agenticon/
    AgentTaskUpdate.java                  -- Agent state + event update parcelable
    AgentTaskState.java                   -- Persistent status bar agent icon state
    AgentTaskEvent.java                   -- Transient status bar agent event
    AgentTaskOutcome.java                 -- Agent update result parcelable

frameworks/base/core/java/com/android/internal/statusbar/
    IStatusBarService.aidl                -- Status bar service Binder interface
    IAgentTaskCallback.aidl               -- Async callback for setAgentTask()

frameworks/base/core/java/android/service/notification/
    NotificationListenerService.java      -- Listener API
    NotificationAssistantService.java     -- Assistant API
    ConditionProviderService.java         -- DND condition API
    StatusBarNotification.java            -- Parcelable wrapper
    ZenPolicy.java                        -- Per-rule DND policy
    ZenModeConfig.java                    -- DND configuration
    Adjustment.java                       -- NAS adjustment data (expanded keys in Android 17)
    flags.aconfig                         -- Notification service flags

frameworks/base/graphics/java/android/graphics/
    BitmapCache.java                      -- Shared ashmem bitmap cache
    drawable/Icon.java                    -- URI downscaling and allocator hints

frameworks/base/graphics/java/android/framework_graphics.aconfig
    downscale_uri_icons / cache_ashmem_bitmaps / icon_allocator_hint
```

**SystemUI, Settings, and Automotive:**
```
frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/
    stack/NotificationStackScrollLayout.java   -- Main shade container
    stack/StackScrollAlgorithm.java            -- Position calculation
    stack/NotificationSectionsManager.kt       -- Section management
    stack/NotificationSwipeHelper.java         -- Swipe-to-dismiss
    collection/coordinator/HsuCoordinator.kt   -- HSU notification filter and logging
    collection/coordinator/shared/AnimatedNotificationUi.kt -- Animated UI flag wrapper
    collection/coordinator/shared/AutomationNotificationUi.kt -- Automation UI flag wrapper
    row/NotificationUiEligibilityCheckerImpl.kt -- Computer Control animated UI gate
    row/NotificationRowImageView.kt            -- Hardware-decoded URI ImageView
    row/NotificationImageViewFactory.kt        -- Factory for NotificationRowImageView
    row/NotifRemoteViewsFactoryContainer.kt    -- Flag-gated RemoteViews factory container
    row/NotificationCustomContentMemoryVerifier.kt -- Custom RemoteViews memory limits
    icon/domain/interactor/NotificationIconsInteractor.kt -- Tri-state icon filtering
    ConversationNotifications.kt               -- Conversation handling
    DynamicPrivacyController.java              -- Lockscreen privacy

frameworks/base/packages/SystemUI/pods/notifications/stack/shared/src/api/
    NotificationPriorityBucket.kt              -- Priority buckets

frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/data/
    repository/NotificationListenerSettingsRepository.kt -- Tri-state icon settings flow
    model/NotificationClutterModel.kt          -- ShowAll / HideSilent / ShowNone model

frameworks/base/packages/SystemUI/compat/src/com/android/systemui/compat/
    NotificationCustomContentCompat.java       -- CHECK_SIZE_OF_INFLATED_CUSTOM_VIEWS

packages/apps/Settings/src/com/android/settings/notification/
    NotificationIconsPreferenceController.java -- Tri-state status bar icon controller
    StatusBarSettingsNotificationApiScreen.kt  -- Catalyst status bar icon screen
    IntelligencePreferenceFragment.java        -- Notification Intelligence settings hub
    SystemHighlightPreferenceFragment.java     -- Rule-based highlight settings

packages/apps/Car/Notification/src/com/android/car/notification/
    CarNotificationListener.java               -- Ranking callback forwarding for Magic Cue
    CarHeadsUpNotificationManager.java         -- Topmost HUN rebinding on ranking updates
    magiccue/MagicCueData.kt                   -- SmartAction / SmartReply data model
    magiccue/MagicCueParser.kt                 -- JSON payload parser
    template/CarNotificationActionsView.java   -- Magic Cue pill binding
```

**WM Shell Bubbles:**
```
frameworks/base/libs/WindowManager/Shell/bubbles/src/com/android/wm/shell/bubbles/
    BubbleController.java                      -- Main bubble coordinator
    BubbleData.java                            -- Bubble data model
    Bubble.java                                -- Single bubble state
    BubbleExpandedView.java                    -- Expanded bubble view
    BubbleTaskView.kt                          -- Embedded activity
    BubblePositioner.java                      -- Position calculations
    BubbleDataRepository.kt                    -- Persistence
```

**Configuration:**
```
frameworks/base/core/res/res/values/config.xml
    config_notificationSignalExtractors     -- Extractor pipeline order
```
