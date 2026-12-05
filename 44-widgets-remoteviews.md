# Chapter 44: Widgets, RemoteViews, and RemoteCompose

Android widgets are one of the platform's oldest and most architecturally distinctive
features. Unlike normal app UI, a widget's view hierarchy lives in a process that did
not create it -- typically the launcher. This cross-process rendering requirement
drives the entire design of `RemoteViews`, `AppWidgetService`, and the new
`RemoteCompose` subsystem.

This chapter traces every layer. It starts with the
provider-side `AppWidgetProvider`. Then it covers the system service that brokers
updates, and the action serialization and inflation pipeline of `RemoteViews`.
Last, it covers the RemoteCompose engine, which may eventually replace the
XML-layout approach altogether.

---

## 44.1 AppWidget Framework

The client-side AppWidget framework is defined in
`frameworks/base/core/java/android/appwidget/`. It consists of 9 Java files (not
all public -- `AppWidgetManagerInternal` is a system-internal interface). Together
they define the contract between widget providers (apps that supply widget
content) and widget hosts (apps that display them).

### 44.1.1 Core Classes

The framework revolves around five central classes:

| Class | Role |
|---|---|
| `AppWidgetProvider` | BroadcastReceiver convenience wrapper for providers |
| `AppWidgetHost` | Host-side connection to AppWidgetService |
| `AppWidgetHostView` | The actual View container that renders RemoteViews |
| `AppWidgetManager` | System-service client proxy (singleton) |
| `AppWidgetProviderInfo` | Parcelable metadata describing a widget provider |

Plus newer additions:

| Class | Role |
|---|---|
| `AppWidgetEvent` | Engagement metrics for widget interactions |
| `PendingHostUpdate` | Queued update types during host reconnection |
| `AppWidgetConfigActivityProxy` | Proxy for cross-profile config activities |
| `AppWidgetManagerInternal` | System-server-internal API surface |

### 44.1.2 AppWidgetProvider -- The Provider Entry Point

`AppWidgetProvider` extends `BroadcastReceiver`. It is a pure convenience
class: everything it does can be accomplished with a raw receiver. Its `onReceive()`
method dispatches to hook methods based on the received intent action:

```java
// frameworks/base/core/java/android/appwidget/AppWidgetProvider.java
public void onReceive(Context context, Intent intent) {
    String action = intent.getAction();
    if (AppWidgetManager.ACTION_APPWIDGET_ENABLE_AND_UPDATE.equals(action)) {
        this.onReceive(context, new Intent(intent)
                .setAction(AppWidgetManager.ACTION_APPWIDGET_ENABLED));
        this.onReceive(context, new Intent(intent)
                .setAction(AppWidgetManager.ACTION_APPWIDGET_UPDATE));
    } else if (AppWidgetManager.ACTION_APPWIDGET_UPDATE.equals(action)) {
        Bundle extras = intent.getExtras();
        if (extras != null) {
            int[] appWidgetIds = extras.getIntArray(
                    AppWidgetManager.EXTRA_APPWIDGET_IDS);
            if (appWidgetIds != null && appWidgetIds.length > 0) {
                this.onUpdate(context,
                        AppWidgetManager.getInstance(context), appWidgetIds);
            }
        }
    } else if (AppWidgetManager.ACTION_APPWIDGET_DELETED.equals(action)) {
        // ...extract single ID, call onDeleted()
    } else if (AppWidgetManager.ACTION_APPWIDGET_OPTIONS_CHANGED.equals(action)) {
        // ...extract options bundle, call onAppWidgetOptionsChanged()
    } else if (AppWidgetManager.ACTION_APPWIDGET_ENABLED.equals(action)) {
        this.onEnabled(context);
    } else if (AppWidgetManager.ACTION_APPWIDGET_DISABLED.equals(action)) {
        this.onDisabled(context);
    } else if (AppWidgetManager.ACTION_APPWIDGET_RESTORED.equals(action)) {
        // ...call onRestored() then onUpdate()
    }
}
```

The dispatch is straightforward, but notice the combined broadcast action
`ACTION_APPWIDGET_ENABLE_AND_UPDATE`. This is a newer optimization (controlled by
the `COMBINED_BROADCAST_ENABLED` DeviceConfig flag). It merges the enable and
initial update into a single broadcast, which reduces widget startup latency.

The hook methods that subclasses override:

| Callback | When Called |
|---|---|
| `onUpdate()` | Periodic update timer fires, or widget first bound |
| `onEnabled()` | First instance of this provider placed on any host |
| `onDisabled()` | Last instance of this provider removed from all hosts |
| `onDeleted()` | A specific widget instance is removed |
| `onAppWidgetOptionsChanged()` | Widget resized or options changed |
| `onRestored()` | Widget instances restored from backup (followed by onUpdate) |

### 44.1.3 AppWidgetHost -- The Host Entry Point

`AppWidgetHost` is the host application's handle to the widget system.
Launcher3, for example, creates an `AppWidgetHost` with a fixed host ID of 1024.

The class has three critical architectural elements:

**1. IPC Callback Stub:**

```java
// frameworks/base/core/java/android/appwidget/AppWidgetHost.java
static class Callbacks extends IAppWidgetHost.Stub {
    private final WeakReference<Handler> mWeakHandler;

    public void updateAppWidget(int appWidgetId, RemoteViews views) {
        if (isLocalBinder() && views != null) {
            views = views.clone();
        }
        Handler handler = mWeakHandler.get();
        if (handler == null) return;
        Message msg = handler.obtainMessage(HANDLE_UPDATE,
                appWidgetId, 0, views);
        msg.sendToTarget();
    }
    // ... providerChanged, appWidgetRemoved, providersChanged, etc.
}
```

Note the `isLocalBinder()` check. When the call originates in the same process
(system_server calling itself), the `RemoteViews` must be cloned. This prevents
shared mutable state corruption.

**2. Handler-based message dispatch:**

Six message types flow from the callback stub through the Handler (`AppWidgetHost.java:66-71`):

| Constant | Value | Meaning |
|---|---|---|
| `HANDLE_UPDATE` | 1 | New RemoteViews available |
| `HANDLE_PROVIDER_CHANGED` | 2 | Provider APK updated |
| `HANDLE_PROVIDERS_CHANGED` | 3 | Available widget list changed |
| `HANDLE_APP_WIDGET_REMOVED` | 4 | Widget instance removed server-side |
| `HANDLE_VIEW_UPDATE_DEFERRED` | 5 | Deferred update for lazy inflation |
| `HANDLE_OPTIONS_CHANGED` | 6 | Widget options updated (guarded by `serialize_all_widget_options`) |

**3. Listener registry (SparseArray):**

```java
private final SparseArray<AppWidgetHostListener> mListeners = new SparseArray<>();
```

Each widget instance is identified by an integer `appWidgetId`. The listener
interface (`AppWidgetHostListener`, `AppWidgetHost.java:513-560`) defines:

- `updateAppWidget(RemoteViews views)` -- apply new content
- `onUpdateProviderInfo(AppWidgetProviderInfo)` -- provider changed
- `updateAppWidgetDeferred(String, int)` -- lazy evaluation path
- `collectWidgetEvent()` -- engagement metrics collection
- `onUpdateAppWidgetOptions(Bundle options)` -- widget options update callback

**Service binding** happens lazily through a static factory. A
`Function<Context, IAppWidgetService>` anonymous class performs one-time
initialization and caches the result in the static `sService` field:

```java
private static final Function<Context, IAppWidgetService> sServiceFactory =
        new Function<>() {
    private final Object mServiceLock = new Object();
    private boolean mServiceInitialized = false;

    @Override
    public IAppWidgetService apply(Context context) {
        synchronized (mServiceLock) {
            if (mServiceInitialized) {
                return sService;
            }
            mServiceInitialized = true;
            // ... bail out unless FEATURE_APP_WIDGETS or
            //     config_enableAppWidgetService is present ...
            IBinder b = ServiceManager.getService(Context.APPWIDGET_SERVICE);
            sService = IAppWidgetService.Stub.asInterface(b);
            return sService;
        }
    }
};
```

### 44.1.4 AppWidgetProviderInfo -- Widget Metadata

`AppWidgetProviderInfo` is a `Parcelable` that describes a widget's
capabilities. It is populated from the `<appwidget-provider>` XML metadata in the
provider's manifest.

Key fields:

| Field | Type | Description |
|---|---|---|
| `provider` | `ComponentName` | Identity of the BroadcastReceiver |
| `minWidth/minHeight` | `int` | Minimum dimensions in pixels |
| `minResizeWidth/Height` | `int` | Minimum resize dimensions |
| `maxResizeWidth/Height` | `int` | Maximum resize dimensions |
| `targetCellWidth/Height` | `int` | Default size in grid cells |
| `updatePeriodMillis` | `int` | Requested update interval (min 30 minutes) |
| `initialLayout` | `int` | Resource ID of the initial layout |
| `initialKeyguardLayout` | `int` | Layout for keyguard display |
| `configure` | `ComponentName` | Configuration activity |
| `resizeMode` | `int` | Bitmask: RESIZE_HORIZONTAL, RESIZE_VERTICAL |
| `widgetCategory` | `int` | HOME_SCREEN, KEYGUARD, SEARCHBOX, NOT_KEYGUARD |
| `widgetFeatures` | `int` | RECONFIGURABLE, HIDE_FROM_PICKER, CONFIGURATION_OPTIONAL |
| `generatedPreviewCategories` | `int` | Categories with generated previews available |

### 44.1.5 AppWidgetEvent -- Engagement Metrics

`AppWidgetEvent` is a newer addition (still flagged under
`engagement_metrics` in `frameworks/base/core/java/android/appwidget/flags.aconfig`)
that tracks user interactions with widgets:

```java
// frameworks/base/core/java/android/appwidget/AppWidgetEvent.java
public final class AppWidgetEvent implements Parcelable {
    public static final int MAX_NUM_ITEMS = 10;

    private final int mAppWidgetId;
    private final Duration mVisibleDuration;
    private final Instant mStart;
    private final Instant mEnd;
    private final Rect mPosition;
    private final int[] mClickedIds;   // max 10 view IDs
    private final int[] mScrolledIds;  // max 10 view IDs
}
```

The `Builder` class tracks visibility windows:

```java
public Builder startVisibility() {
    long now = System.currentTimeMillis();
    if (now < mStart) mStart = now;
    mLastVisibilityChangeMillis = SystemClock.uptimeMillis();
    return this;
}

public Builder endVisibility() {
    long now = System.currentTimeMillis();
    if (now > mEnd) mEnd = now;
    mDurationMillis += SystemClock.uptimeMillis() - mLastVisibilityChangeMillis;
    return this;
}
```

Events are serialized to `PersistableBundle` and reported to `UsageStatsManager` via
`AppWidgetHost.reportAllWidgetEvents()`
(`frameworks/base/core/java/android/appwidget/AppWidgetHost.java:654`). A provider
queries its own widgets' events through `AppWidgetManager.queryAppWidgetEvents()`
(see Section 44.10.3).

### 44.1.6 Widget Lifecycle

```mermaid
sequenceDiagram
    participant User
    participant Launcher as Launcher (AppWidgetHost)
    participant AWS as AppWidgetService
    participant Provider as Widget Provider App

    User->>Launcher: Long-press, pick widget
    Launcher->>AWS: allocateAppWidgetId()
    AWS-->>Launcher: appWidgetId = 42
    Launcher->>AWS: bindAppWidgetIdIfAllowed(42, provider)
    AWS->>Provider: ACTION_APPWIDGET_ENABLED (first instance)
    AWS->>Provider: ACTION_APPWIDGET_UPDATE [ids: 42]
    Provider->>Provider: onUpdate() -> build RemoteViews
    Provider->>AWS: updateAppWidget(42, remoteViews)
    AWS->>Launcher: Callbacks.updateAppWidget(42, views)
    Launcher->>Launcher: AppWidgetHostView.updateAppWidget(views)
    Note over Launcher: RemoteViews.apply() inflates layout

    loop Periodic Updates
        AWS->>Provider: ACTION_APPWIDGET_UPDATE
        Provider->>AWS: updateAppWidget(42, newViews)
        AWS->>Launcher: Callbacks.updateAppWidget(42, newViews)
        Launcher->>Launcher: RemoteViews.reapply()
    end

    User->>Launcher: Remove widget
    Launcher->>AWS: deleteAppWidgetId(42)
    AWS->>Provider: ACTION_APPWIDGET_DELETED [id: 42]
    AWS->>Provider: ACTION_APPWIDGET_DISABLED (last instance)
```

### 44.1.7 AppWidgetHostView -- View Container

`AppWidgetHostView` (in `frameworks/base/core/java/android/appwidget/AppWidgetHostView.java`)
extends `FrameLayout` and implements `AppWidgetHostListener`. It is the actual
`View` placed in the host's layout hierarchy. Key responsibilities:

1. **Inflate or reapply RemoteViews** when `updateAppWidget()` is called
2. **Handle error states** -- display an error layout when the provider crashes
3. **Support engagement metrics** via `AppWidgetEvent.Builder`
4. **Apply color resources** for dynamic theming
5. **Manage keyguard vs. home screen** layout switching based on `OPTION_APPWIDGET_HOST_CATEGORY`

The `updateAppWidget()` method decides between `apply()` (first time) and
`reapply()` (subsequent updates with compatible layouts):

```java
public void updateAppWidget(RemoteViews remoteViews) {
    // ... null checks, error handling ...
    if (mView != null) {
        mView = remoteViews.reapply(/* ... */);
    } else {
        mView = remoteViews.apply(/* ... */);
    }
}
```

---

## 44.2 AppWidgetService

The system-side `AppWidgetService` manages registration, binding, updates, and
security policy for all widgets across all users. The implementation lives in
`frameworks/base/services/appwidget/java/com/android/server/appwidget/`.

### 44.2.1 Service Architecture

The service implementation comprises `AppWidgetService.java`, `AppWidgetServiceImpl.java`,
and dedicated helper classes in that package:

| Class | Role |
|---|---|
| `AppWidgetService.java` | Lifecycle wrapper, registered as `APPWIDGET_SERVICE` |
| `AppWidgetServiceImpl.java` | The actual IPC implementation |
| `AppWidgetIdGenerator.java` | Per-user widget ID allocation |
| `AppWidgetManifestParser.java` | XML `<appwidget-provider>` metadata parser |
| `AppWidgetPackageResolver.java` | Package and receiver query helper |
| `AppWidgetPreviewUtil.java` | Generated preview persistence helper |
| `AppWidgetXmlUtil.java` | XML state serialization helper |
| `AppWidgetShellCommand.java` | `cmd appwidget` shell command handler |
| `ReportWidgetEventsJob.java` | Periodic engagement-metrics collection job |

`AppWidgetServiceImpl` extends `IAppWidgetService.Stub` and implements
`WidgetBackupProvider` and `OnCrossProfileWidgetProvidersChangeListener`. Its internal
`Host` record also implements `IBinder.DeathRecipient` (`AppWidgetServiceImpl.java:6229,6348-6374`)
to clear stale callbacks when a host process dies.

### 44.2.2 Internal Data Model

The service maintains five core data structures, all protected by `mLock`:

```java
// frameworks/base/services/appwidget/java/.../AppWidgetServiceImpl.java
private final ArrayList<Widget> mWidgets = new ArrayList<>();
private final ArrayList<Host> mHosts = new ArrayList<>();
private final ArrayList<Provider> mProviders = new ArrayList<>();
private final ArraySet<Pair<Integer, String>> mPackagesWithBindWidgetPermission
        = new ArraySet<>();
private final SparseBooleanArray mLoadedUserIds = new SparseBooleanArray();
```

The relationships form a many-to-many graph:

#### Provider, host, and widget entity relationships

```mermaid
erDiagram
    PROVIDER ||--o{ WIDGET : "provides"
    HOST ||--o{ WIDGET : "displays"
    WIDGET {
        int appWidgetId
        RemoteViews views
        Bundle options
    }
    PROVIDER {
        ProviderId id
        AppWidgetProviderInfo info
        ArrayList widgets
        PendingIntent broadcast
    }
    HOST {
        int hostId
        String packageName
        IAppWidgetHost callbacks
    }
```

### 44.2.3 Widget Allocation and Binding

When a host requests a new widget:

1. **`allocateAppWidgetId()`** assigns a monotonically increasing integer from
   `mNextAppWidgetIds` (per-user). Creates a `Widget` object and associates it
   with the calling `Host`.

2. **`bindAppWidgetIdIfAllowed()`** or **`bindAppWidgetId()`** links the widget
   to a specific `Provider`. This triggers:
   - Security policy check (caller must have `BIND_APPWIDGET` permission or
     per-package allowlist in `mPackagesWithBindWidgetPermission`)
   - Cross-profile checks via `DevicePolicyManagerInternal`
   - Scheduling the initial `ACTION_APPWIDGET_UPDATE` broadcast

### 44.2.4 Update Pipeline

When a provider calls `AppWidgetManager.updateAppWidget()`:

#### Widget update dispatch and PendingHostUpdate queue

```mermaid
flowchart TD
    A[Provider calls updateAppWidget] --> B[AppWidgetManager.updateAppWidget]
    B --> C[IAppWidgetService.updateAppWidgetIds]
    C --> D[AppWidgetServiceImpl.updateAppWidgetIds]
    D --> E{For each widget ID}
    E --> F[Store RemoteViews in Widget.views]
    F --> G[Increment UPDATE_COUNTER]
    G --> H{Host currently listening?}
    H -->|Yes| I[host.callbacks.updateAppWidget]
    H -->|No| J[Queue as PendingHostUpdate]
    I --> K[Handler dispatches to AppWidgetHostView]
    J --> L[Delivered on next startListening]
```

The `PendingHostUpdate` mechanism (`PendingHostUpdate.java:27-29`) handles the case when
a host calls `stopListening()` (e.g., activity goes to background). When `startListening()`
is called again, all queued updates are delivered in order (`AppWidgetHost.java:250-273`):

```java
public void startListening() {
    List<PendingHostUpdate> updates;
    updates = mService.startListening(mCallbacks, mContextOpPackageName,
            mHostId, idsToUpdate).getList();
    for (PendingHostUpdate update : updates) {
        switch (update.type) {
            case PendingHostUpdate.TYPE_VIEWS_UPDATE:
                updateAppWidgetView(update.appWidgetId, update.views);
                break;
            case PendingHostUpdate.TYPE_PROVIDER_CHANGED:
                onProviderChanged(update.appWidgetId, update.widgetInfo);
                break;
            case PendingHostUpdate.TYPE_APP_WIDGET_REMOVED:
                dispatchOnAppWidgetRemoved(update.appWidgetId);
                break;
        }
    }
}
```

### 44.2.5 Periodic Updates via AlarmManager

The service schedules periodic updates using `AlarmManager` with a minimum
period of 30 minutes (enforced by `MIN_UPDATE_PERIOD`):

```java
// AppWidgetServiceImpl.java
private static final int MIN_UPDATE_PERIOD = DEBUG ? 0 : 30 * 60 * 1000;
```

### 44.2.6 Bitmap Memory Limits

The service computes a maximum bitmap memory budget based on the display size:

```java
private void computeMaximumWidgetBitmapMemory() {
    Display display = mContext.getDisplayNoVerify();
    Point size = new Point();
    display.getRealSize(size);
    // 1.5 * 4 bytes/pixel * w * h ==> 6 * w * h
    mMaxWidgetBitmapMemory = 6 * size.x * size.y;
}
```

This limit is enforced by
`AppWidgetServiceImpl.ensureWidgetViewsMemoryLimitLocked()`
(`AppWidgetServiceImpl.java:3107-3166`) when the service stores a widget update.
On a 1080x2400 display, the budget is approximately 15.5 MB. For providers
targeting Android 17 (`CINNAMON_BUN`), `ENFORCE_WIDGET_TOTAL_MEMORY_LIMIT`
(`AppWidgetServiceImpl.java:196-198`) sums both `estimateMemoryUsage()` and
`estimateIconMemoryUsage()` against `mMaxWidgetBitmapMemory`. When
`enforce_remote_compose_limits` is enabled, the method also checks
`estimateDrawInstructionsMemoryUsage()` against the 21 MB
`MAX_REMOTE_COMPOSE_SIZE` cap (see Section 44.12.1).

### 44.2.7 State Persistence

Widget state is persisted per user to an XML file at
`/data/system/users/<userId>/appwidgets.xml` (via
`Environment.getUserSystemDirectory()`; the `/data/system_ce/<user>/appwidget/`
directory holds only generated previews, not the state XML):

```java
private static final String STATE_FILENAME = "appwidgets.xml";
private static final int CURRENT_VERSION = 1;
```

The `handleSaveMessage()` method converts state to bytes under `mLock`, then
writes to disk outside the lock to minimize contention.

### 44.2.8 Generated Previews

Widget providers can set generated previews (snapshots of widget content for the
picker) via `AppWidgetManager.setWidgetPreview()`. These are stored in
`/data/system_ce/<user>/appwidget/previews/` and are rate-limited:

```java
private static final long DEFAULT_GENERATED_PREVIEW_RESET_INTERVAL_MS =
        Duration.ofHours(1).toMillis();
private static final int DEFAULT_GENERATED_PREVIEW_MAX_CALLS_PER_INTERVAL = 2;
private static final int DEFAULT_GENERATED_PREVIEW_MAX_PROVIDERS = 50;
```

### 44.2.9 Engagement Metrics Reporting

The `reportWidgetEvents()` method accepts `AppWidgetEvent[]` from hosts and
forwards them to `UsageStatsManager` as `USER_INTERACTION` events. A
`ReportWidgetEventsJob` periodically triggers collection:

```java
private static final long DEFAULT_WIDGET_EVENTS_REPORT_INTERVAL_MS =
        Duration.ofHours(1).toMillis();
```

### 44.2.10 Security Policy and Limits

Hard limits prevent abuse:

| Limit | Value |
|---|---|
| Maximum hosts per package | 20 |
| Maximum widgets per host | 200 |
| Minimum update period | 30 minutes |
| Generated preview API calls per hour | 2 |
| Maximum providers with previews | 50 |

---

## 44.3 RemoteViews

`RemoteViews` is the central mechanism for cross-process UI in Android. Defined in
`frameworks/base/core/java/android/widget/RemoteViews.java`, it
serializes a description of view modifications as `Parcelable` actions. These
actions can be sent over Binder, then applied (inflated) in the receiving process.

### 44.3.1 Architecture Overview

```mermaid
flowchart LR
    subgraph PP["Provider Process"]
        A[Build RemoteViews] --> B[Add Actions]
        B --> C[Parcel via Binder]
    end
    subgraph system_server
        C --> D[Store in Widget.views]
    end
    subgraph HP["Host Process"]
        D --> E[Unparcel RemoteViews]
        E --> F{First time?}
        F -->|Yes| G["apply() -> inflate layout + run actions"]
        F -->|No| H["reapply() -> run actions on existing views"]
        G --> I[Live View Hierarchy]
        H --> I
    end
```

### 44.3.2 Supported Views

`RemoteViews` restricts which `View` classes can be used. Views must be annotated
with `@RemoteView`:

**Layouts (ViewGroups):**

- `AdapterViewFlipper`
- `FrameLayout`
- `GridLayout`
- `GridView`
- `LinearLayout`
- `ListView`
- `RelativeLayout`
- `StackView`
- `ViewFlipper`

**Widgets (Leaf Views):**

- `AnalogClock`, `Button`, `Chronometer`, `ImageButton`, `ImageView`
- `ProgressBar`, `TextClock`, `TextView`

**API 31+ additions:**

- `CheckBox`, `RadioButton`, `RadioGroup`, `Switch`

The filter is enforced at inflation time:

```java
// RemoteViews.java
private static final LayoutInflater.Filter INFLATER_FILTER =
        (clazz) -> clazz.isAnnotationPresent(RemoteViews.RemoteView.class);
```

### 44.3.3 Action System

Every mutation to a `RemoteViews` object creates an `Action` that is appended to
an internal `ArrayList<Action>`:

```java
@UnsupportedAppUsage
private ArrayList<Action> mActions;
```

Each `Action` subclass has a unique tag for parceling. Here are the defined tags:

| Tag Constant | Value | Purpose |
|---|---|---|
| `SET_ON_CLICK_RESPONSE_TAG` | 1 | Click handlers |
| `REFLECTION_ACTION_TAG` | 2 | Generic setter via reflection |
| `SET_DRAWABLE_TINT_TAG` | 3 | Drawable tinting |
| `VIEW_GROUP_ACTION_ADD_TAG` | 4 | Add child RemoteViews |
| `VIEW_CONTENT_NAVIGATION_TAG` | 5 | Content navigation |
| `SET_EMPTY_VIEW_ACTION_TAG` | 6 | Set empty view for adapter |
| `VIEW_GROUP_ACTION_REMOVE_TAG` | 7 | Remove child views |
| `SET_PENDING_INTENT_TEMPLATE_TAG` | 8 | Collection click template |
| `TEXT_VIEW_DRAWABLE_ACTION_TAG` | 11 | Compound drawables |
| `IMAGE_REFLECTION_ACTION_TAG` | 12 | Image (`Icon` / converted `Bitmap`) via reflection |
| `TEXT_VIEW_SIZE_ACTION_TAG` | 13 | Text size |
| `VIEW_PADDING_ACTION_TAG` | 14 | View padding |
| `SET_REMOTE_INPUTS_ACTION_TAG` | 18 | Remote input for notifications |
| `LAYOUT_PARAM_ACTION_TAG` | 19 | Layout parameters |
| `SET_RIPPLE_DRAWABLE_COLOR_TAG` | 21 | Ripple effect color |
| `SET_INT_TAG_TAG` | 22 | Integer tag on view |
| `REMOVE_FROM_PARENT_ACTION_TAG` | 23 | Remove from parent |
| `RESOURCE_REFLECTION_ACTION_TAG` | 24 | Resource-based reflection |
| `COMPLEX_UNIT_DIMENSION_REFLECTION_ACTION_TAG` | 25 | Dimension units |
| `SET_COMPOUND_BUTTON_CHECKED_TAG` | 26 | CheckBox/Switch checked |
| `SET_RADIO_GROUP_CHECKED` | 27 | RadioGroup selection |
| `SET_VIEW_OUTLINE_RADIUS_TAG` | 28 | View outline radius |
| `SET_ON_CHECKED_CHANGE_RESPONSE_TAG` | 29 | Checked change handler |
| `NIGHT_MODE_REFLECTION_ACTION_TAG` | 30 | Dark mode variant |
| `SET_REMOTE_COLLECTION_ITEMS_ADAPTER_TAG` | 31 | Collection items |
| `ATTRIBUTE_REFLECTION_ACTION_TAG` | 32 | Theme attribute |
| `SET_REMOTE_ADAPTER_TAG` | 33 | New-style adapter |
| `SET_ON_STYLUS_HANDWRITING_RESPONSE_TAG` | 34 | Stylus handwriting |
| `SET_DRAW_INSTRUCTION_TAG` | 35 | RemoteCompose instructions |

The `Action` base class defines the contract:

```java
// RemoteViews.java
private abstract static class Action {
    @IdRes int mViewId;

    public abstract void apply(View root, ViewGroup rootParent,
            ActionApplyParams params) throws ActionException;

    public static final int MERGE_REPLACE = 0;
    public static final int MERGE_APPEND = 1;
    public static final int MERGE_IGNORE = 2;

    public int mergeBehavior() { return MERGE_REPLACE; }
    public abstract int getActionTag();
    public String getUniqueKey() {
        return (getActionTag() + "_" + mViewId);
    }

    // Async variant for background preparation
    public Action initActionAsync(ViewTree root, ViewGroup rootParent,
            ActionApplyParams params) {
        return this;
    }
}
```

### 44.3.4 Reflection Actions

The most general `Action` type is `ReflectionAction`, which invokes arbitrary
setter methods on views. When you call `RemoteViews.setTextViewText()`, it creates
a `ReflectionAction` that calls `setText()`:

```java
public void setTextViewText(@IdRes int viewId, CharSequence text) {
    setCharSequence(viewId, "setText", text);
}
```

The reflection lookup is cached in `sMethods` (an `ArrayMap<MethodKey, MethodArgs>`)
using `MethodHandle` for efficient invocation.

### 44.3.5 Layout Modes

`RemoteViews` supports three modes for responsive layouts:

| Mode | Constant | Description |
|---|---|---|
| Normal | `MODE_NORMAL` | Single layout |
| Landscape/Portrait | `MODE_HAS_LANDSCAPE_AND_PORTRAIT` | Two layouts by orientation |
| Sized | `MODE_HAS_SIZED_REMOTEVIEWS` | Multiple layouts by size (up to 16) |

The sized mode (API 31+) allows providers to supply multiple `RemoteViews` at
different breakpoints:

```java
public RemoteViews(Map<SizeF, RemoteViews> remoteViews) {
    // Creates a sized RemoteViews with up to MAX_INIT_VIEW_COUNT (16) variants
}
```

### 44.3.6 Image Cache

Images (both `Icon` and `Bitmap` values) are deduplicated via `ImageCache`
(`RemoteViews.java:398,2510-2676`), which replaced the older `BitmapCache`:

```java
// frameworks/base/core/java/android/widget/RemoteViews.java
private ImageCache mImageCache = new ImageCache();
```

Only the root `RemoteViews` in a hierarchy stores `mImageCache`. Nested
`RemoteViews` reference the root cache by integer index. Each entry is a
`LocalImage` (`RemoteViews.java:2682-2780`) wrapping an `Icon` and tracking
`mIsConvertedFromBitmap`. Calling `setBitmap()` or `setImageViewBitmap()` inserts
the bitmap into `mImageCache` and adds an `ImageReflectionAction`
(`RemoteViews.java:2782-2852,8250-8257`). Calling `setUri()` with
`"setImageURI"` also delegates to `setImageViewIcon()` (`RemoteViews.java:8232-8238`).
The `reduceImageSizes()` method scales every cached `Icon` to the requested bounds
(`RemoteViews.java:536-544`):

```java
public void reduceImageSizes(int maxWidth, int maxHeight) {
    for (LocalImage image : mImageCache.mEntries) {
        Icon icon = image.getIcon();
        if (icon != null) {
            icon.scaleDownIfNecessary(maxWidth, maxHeight);
        }
    }
    mImageCache.rebuildHashes();
}
```

### 44.3.7 Apply vs. Reapply

The two core operations:

**`apply()`** -- Full inflation:

1. Inflates the XML layout resource using `LayoutInflater` with the `INFLATER_FILTER`
2. Walks the action list and applies each action to the inflated view tree
3. Returns the inflated root `View`

**`reapply()`** -- Incremental update:

1. Reuses the existing view hierarchy (no re-inflation)
2. Selects the matching sized/orientation variant via `getRemoteViewsToReapply()`
3. Re-runs that RemoteViews' full action list against the existing tree via
   `performApply()`

The `MERGE_REPLACE` / `MERGE_APPEND` / `MERGE_IGNORE` constants on `Action` are
not part of reapply. They drive the separate `mergeRemoteViews()` API (`@hide`),
which combines two RemoteViews *before* application -- for example,
`AppWidgetServiceImpl` uses it for partial widget updates. Actions with
`MERGE_REPLACE` overwrite a previous action with the same unique key; those with
`MERGE_APPEND` accumulate (e.g., adding children):

```java
public void mergeRemoteViews(RemoteViews newRv) {
    HashMap<String, Action> map = new HashMap<>();
    for (Action a : mActions) {
        map.put(a.getUniqueKey(), a);
    }
    for (Action a : copy.mActions) {
        String key = a.getUniqueKey();
        int mergeBehavior = a.mergeBehavior();
        if (map.containsKey(key) && mergeBehavior == Action.MERGE_REPLACE) {
            mActions.remove(map.get(key));
        }
        if (mergeBehavior == MERGE_REPLACE || mergeBehavior == MERGE_APPEND) {
            mActions.add(a);
        }
    }
    reconstructCaches();
}
```

### 44.3.8 Async Apply

For smoother UI, `RemoteViews` supports async inflation:

```java
public CancellationSignal applyAsync(Context context, ViewGroup parent,
        Executor executor, OnViewAppliedListener listener) {
    // Inflate and apply on executor thread, callback on UI thread
}
```

Actions can override `initActionAsync()` to perform expensive work (like parsing
RemoteCompose documents) off the UI thread, then return a lightweight `RuntimeAction`
that runs on UI.

### 44.3.9 The Serialization Pipeline

```mermaid
flowchart TD
    subgraph "Provider Process"
        A["new RemoteViews(pkg, layoutId)"] --> B["setTextViewText(id, text)"]
        B --> C["setOnClickPendingIntent(id, pi)"]
        C --> D["setImageViewResource(id, resId)"]
        D --> E["Parcel.writeParcelable(rv)"]
    end

    E -->|"Binder Transaction"| F

    subgraph "system_server"
        F["IAppWidgetService.updateAppWidget"] --> G["Store in Widget.views"]
    end

    G -->|"Binder Callback"| H

    subgraph "Host Process (Launcher)"
        H["Callbacks.updateAppWidget(id, views)"] --> I["Unparcel RemoteViews"]
        I --> J["LayoutInflater.inflate(layoutId)"]
        J --> K["forEach action: action.apply(root)"]
        K --> L["View hierarchy updated"]
    end
```

The parceling process (`RemoteViews.writeToParcel()`, `RemoteViews.java:9520-9571`) writes:

1. Mode integer (normal, landscape/portrait, or sized)
2. `ImageCache` (only at root)
3. `ApplicationInfoCache` (only at root, deduplicating `ApplicationInfo` across nested views)
4. `RemoteCollectionCache` (only at root)
5. `ApplicationInfo` ID, optional ideal size, layout ID, view ID, light background layout ID, and actions
6. Apply flags, provider instance ID, `mHasDrawInstructions` boolean, and `mOriginalDensity` float

### 44.3.10 RemoteViewsAdapter and RemoteViewsService

For collection widgets (ListView, GridView, StackView), a different mechanism
is needed because the adapter data may be large and dynamic.

**`RemoteViewsService`** is an abstract `Service` that hosts
`RemoteViewsFactory` instances:

```java
// frameworks/base/core/java/android/widget/RemoteViewsService.java
public interface RemoteViewsFactory {
    void onCreate();
    void onDataSetChanged();  // Heavy work allowed synchronously
    void onDestroy();
    int getCount();
    RemoteViews getViewAt(int position);
    RemoteViews getLoadingView();
    int getViewTypeCount();
    long getItemId(int position);
    boolean hasStableIds();
}
```

**`RemoteViewsAdapter`** is the host-side adapter that connects
to the `RemoteViewsService` via `IRemoteViewsFactory` (AIDL). It manages:

- Service connection lifecycle
- View caching and recycling
- Loading views during async fetch
- Data change notifications via `notifyDataSetChanged()`

The newer `RemoteCollectionItems` API (API 31+) allows inline collection data
without a service, reducing IPC overhead:

```java
new RemoteViews.RemoteCollectionItems.Builder()
    .addItem(id, remoteViewsForItem)
    .setHasStableIds(true)
    .build();
```

### 44.3.11 DrawInstructions -- Bridge to RemoteCompose

The `SET_DRAW_INSTRUCTION_TAG` (35) action connects `RemoteViews` to the new
`RemoteCompose` system:

```java
// RemoteViews.java
@FlaggedApi(FLAG_DRAW_DATA_PARCEL)
public RemoteViews(@NonNull final DrawInstructions drawInstructions) {
    Objects.requireNonNull(drawInstructions);
    mHasDrawInstructions = true;
    addAction(new SetDrawInstructionAction(drawInstructions));
}
```

`SetDrawInstructionAction` applies the draw instructions to a `RemoteComposePlayer`:

```java
private class SetDrawInstructionAction extends Action {
    private final DrawInstructions mInstructions;

    @Override
    public void apply(View root, ViewGroup rootParent, ActionApplyParams params) {
        applyAction(root, (player, doc) -> {
            player.setDocument(doc);
            applyActionListener(player, params);
            return ACTION_NOOP;
        });
    }

    @Override
    public final Action initActionAsync(ViewTree root, ViewGroup rootParent,
            ActionApplyParams params) {
        return applyAction(root.mRoot, (player, doc) -> {
            PreparedDocument preparedDoc = player.prepareDocument(doc);
            return preparedDoc == null ? ACTION_NOOP
                : new RunnableAction(() -> {
                    player.setPreparedDocument(preparedDoc);
                    applyActionListener(player, params);
                });
        });
    }
}
```

The `initActionAsync` variant enables background document parsing, keeping the
UI thread responsive. For the Android 17 QPR2 payload limits, player
replacement hook, and XR extraction APIs, see Section 44.12.

---

## 44.4 RemoteViews in Notifications

Notifications are the other major consumer of `RemoteViews`. While most notifications
use the platform's standard templates, custom notifications use `RemoteViews` directly.

### 44.4.1 Notification Template System

The `Notification.Builder` creates `RemoteViews` internally for standard templates:

```java
Notification.Builder builder = new Notification.Builder(context, channelId)
    .setContentTitle("Title")
    .setContentText("Content");
```

Internally, `Notification.Builder.createContentView()` constructs a `RemoteViews`
from system layout resources and populates it with actions for title, text, icon, etc.

Custom notifications provide their own RemoteViews:

```java
RemoteViews customView = new RemoteViews(getPackageName(),
        R.layout.notification_custom);
customView.setTextViewText(R.id.title, "Custom Title");
builder.setCustomContentView(customView);
```

### 44.4.2 SystemUI's NotifRemoteViewsFactory

SystemUI uses `NotifRemoteViewsFactory` (in
`frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/NotifRemoteViewsFactory.kt`)
to intercept view inflation within notification RemoteViews:

```kotlin
// NotifRemoteViewsFactory.kt
interface NotifRemoteViewsFactory {
    fun instantiate(
        row: ExpandableNotificationRow,
        @InflationFlag layoutType: Int,
        parent: View?,
        name: String,
        context: Context,
        attrs: AttributeSet
    ): View?
}
```

This factory pattern is a `LayoutInflater.Factory2`-style, name-based
substitution: SystemUI swaps in optimized implementations for standard views
within notifications. The in-tree implementations include
`PrecomputedTextViewFactory`, `NotificationOptimizedLinearLayoutFactory`,
`BigPictureLayoutInflaterFactory`, `NotificationViewFlipperFactory`,
`NotificationRowIconViewInflaterFactory`, `NotificationImageViewFactory`, and
`CentralizedImageLayoutInflaterFactory`. When `replaceable_remote_compose_player`
is disabled, `DrawInstructions` content bypasses `LayoutInflater` inside
`RemoteViews.inflateViewInternal()`. When that flag is enabled, `RemoteViews`
inflates `R.layout.remote_compose_player` through `LayoutInflater` (see Section
44.12.2 and Section 44.13.4).

### 44.4.3 NotifRemoteViewCache

The `NotifRemoteViewCache` interface (implemented by `NotifRemoteViewCacheImpl`)
caches the `RemoteViews` for a notification's content views. This lets a rebind
reuse them instead of re-extracting them from the notification:

```java
// NotifRemoteViewCache.java
public interface NotifRemoteViewCache {
    boolean hasCachedView(NotificationEntry entry, @InflationFlag int flag);
    @Nullable RemoteViews getCachedView(NotificationEntry entry,
            @InflationFlag int flag);
    void putCachedView(NotificationEntry entry, @InflationFlag int flag,
            RemoteViews remoteView);
    void removeCachedView(NotificationEntry entry, @InflationFlag int flag);
    // ...
}
```

### 44.4.4 Security Considerations

Notification RemoteViews run in SystemUI's process with elevated privileges.
Several security measures apply:

1. **View filtering**: The `INFLATER_FILTER` ensures only `@RemoteView`-annotated
   classes can be instantiated
2. **Nesting limits**: `MAX_NESTED_VIEWS = 10` prevents stack overflow
3. **Bitmap limits**: `reduceImageSizes()` is called before display
4. **URI grants**: `visitUris()` collects all referenced URIs so appropriate
   permission grants can be issued
5. **PendingIntent validation**: Actions with PendingIntents are validated
   against the calling package

---

## 44.5 RemoteCompose Architecture

RemoteCompose is a rendering system within AOSP that provides a
programmatic alternative to XML layouts for cross-process rendering. Located in
`frameworks/base/core/java/com/android/internal/widget/remotecompose/`, it
comprises 343 Java files.

### 44.5.1 Design Goals

RemoteCompose addresses fundamental limitations of the XML-based `RemoteViews`:

1. **Static layout**: XML layouts cannot express animations, data-driven values,
   or conditional rendering without full re-serialization
2. **Limited view set**: Only `@RemoteView`-annotated views are available
3. **Performance**: Each update requires full Parcel serialization over Binder
4. **Expressiveness**: Complex visual designs require many actions

RemoteCompose replaces this with a binary bytecode format (`WireBuffer`). The
format encodes draw operations, layout instructions, variables, expressions, and
animations into a compact document. A player can render this document.

### 44.5.2 Architecture Split: core/ and player/

```mermaid
flowchart TB
    subgraph "core/ (Platform-independent)"
        A[CoreDocument] --> B[Operations]
        A --> C[WireBuffer]
        A --> D[RemoteComposeState]
        A --> E[TimeVariables]
        B --> F["operations/ (100+ classes)"]
        B --> G["operations/layout/"]
        B --> H["operations/layout/modifiers/"]
    end

    subgraph "player/ (Android-specific)"
        I[RemoteComposePlayer] --> J[RemoteDocument]
        I --> K[RemoteComposeView]
        K --> L[AndroidPaintContext]
        K --> M[AndroidRemoteContext]
        I --> N["accessibility/"]
        I --> O["platform/"]
    end

    A -.->|"document instance"| J
    L -.->|"implements"| P[PaintContext]
```

The `core/` package is designed to be platform-independent -- it could theoretically
run on non-Android JVMs. The `player/` package binds to Android APIs (`Canvas`,
`Paint`, `View` system, accessibility).

### 44.5.3 CoreDocument

`CoreDocument` (in `core/CoreDocument.java`) is the central data structure. It
contains:

```java
// frameworks/base/.../remotecompose/core/CoreDocument.java
public class CoreDocument implements Serializable {
    public static final int MAJOR_VERSION = 1;
    public static final int MINOR_VERSION = 5;
    public static final int PATCH_VERSION = 0;
    public static final int DOCUMENT_API_LEVEL = 11;

    ArrayList<Operation> mOperations = new ArrayList<>();
    RootLayoutComponent mRootLayoutComponent = null;
    RemoteComposeState mRemoteComposeState = new RemoteComposeState();
    TimeVariables mTimeVariables = new TimeVariables();
    Version mVersion;
    String mContentDescription;
    long mRequiredCapabilities = 0L;
    int mWidth = 0;
    int mHeight = 0;
    int mContentScroll, mContentSizing, mContentMode;
    int mContentAlignment = RootContentBehavior.ALIGNMENT_CENTER;
    RemoteComposeBuffer mBuffer = new RemoteComposeBuffer();
    // ... expression maps, clock, touch operations ...
}
```

The document lifecycle:

1. **Construction**: Created on the provider side, operations are appended
2. **Serialization**: Written to a `RemoteComposeBuffer` (byte stream)
3. **Transport**: Embedded in `RemoteViews` as `DrawInstructions`
4. **Deserialization**: `initFromBuffer()` reconstructs operations
5. **Initialization**: `initializeContext()` loads resources, caches bitmaps
6. **Painting**: `paint()` executes operations via a `PaintContext`

### 44.5.4 WireBuffer

`WireBuffer` (in `core/WireBuffer.java`) is the binary encoding layer:

```java
// frameworks/base/.../remotecompose/core/WireBuffer.java
public class WireBuffer {
    int mMaxSize;
    byte[] mBuffer;
    int mIndex = 0;
    int mSize = 0;
    boolean[] mValidOperations = new boolean[256];

    // Default ctor allocates Limits.BUFFER_SIZE (1 MB) into mBuffer.
    public WireBuffer() {
        this(Limits.BUFFER_SIZE);
    }

    public void start(int type) {
        if (!mValidOperations[type]) {
            throw new RuntimeException(
                    "Operation " + type + " is not supported for this version");
        }
        mStartingIndex = mIndex;
        writeByte(type);
    }
}
```

The buffer supports:

- Primitive types: `writeByte`, `writeInt`, `writeFloat`, `writeLong`
- Strings via length-prefixed encoding
- Auto-resizing when capacity is exceeded
- Version-gated operations via `mValidOperations` array

### 44.5.5 PaintContext

`PaintContext` (in `core/PaintContext.java`) is the abstract rendering interface:

```java
// frameworks/base/.../remotecompose/core/PaintContext.java
public abstract class PaintContext {
    public static final int TEXT_MEASURE_MONOSPACE_WIDTH = 0x01;
    public static final int TEXT_MEASURE_FONT_HEIGHT = 0x02;
    public static final int TEXT_MEASURE_SPACES = 0x04;
    public static final int TEXT_COMPLEX = 0x08;

    protected RemoteContext mContext;

    public abstract void drawBitmap(int imageId,
            int srcLeft, int srcTop, int srcRight, int srcBottom,
            int dstLeft, int dstTop, int dstRight, int dstBottom, int cdId);
    public abstract void scale(float scaleX, float scaleY);
    public abstract void translate(float translateX, float translateY);
    public abstract void drawArc(float left, float top, float right,
            float bottom, float startAngle, float sweepAngle);
    public abstract void drawSector(/*...*/);
    public abstract void drawCircle(float x, float y, float radius);
    public abstract void drawLine(float x1, float y1, float x2, float y2);
    public abstract void drawRect(float l, float t, float r, float b);
    public abstract void drawRoundRect(/*...*/);
    public abstract void drawOval(/*...*/);
    public abstract void drawTextRun(/*...*/);
    public abstract void drawComplexText(/*...*/);
    public abstract void drawTextOnPath(/*...*/);
    public abstract void drawPath(/*...*/);
    // ... matrix operations, clipping, paint state ...
}
```

This abstraction allows the core to express rendering without depending on
Android's `Canvas` API directly.

### 44.5.6 RemoteComposeState

`RemoteComposeState` (in `core/RemoteComposeState.java`) manages the runtime
state of a document:

```java
// frameworks/base/.../remotecompose/core/RemoteComposeState.java
public class RemoteComposeState implements CollectionsAccess {
    public static final int START_ID = 42;
    public static final int BITMAP_TEXTURE_ID_OFFSET = 2000;

    private final IntMap<Object> mIntDataMap = new IntMap<>();
    private final HashMap<Object, Integer> mDataIntMap = new HashMap<>();
    private final IntFloatMap mFloatMap = new IntFloatMap();
    private final IntIntMap mIntegerMap = new IntIntMap();
    private final IntIntMap mColorMap = new IntIntMap();
    private final IntMap<DataMap> mDataMapMap = new IntMap<>();
    private final IntMap<Object> mPathMap = new IntMap<>();
}
```

This state holds:

- **Named data**: Bitmaps, text strings, paths, shaders -- all indexed by integer ID
- **Variables**: Floats, integers, colors -- with override flags for host-side values
- **Collections**: Lists and maps for data-driven content
- **Path data**: Pre-computed path coordinates and winding rules

---

## 44.6 RemoteCompose Operations

The `operations/` directory under `core/` contains 100+ operation classes. Each
operation has a unique opcode defined in `Operations.java`.

### 44.6.1 Operation Registry

`Operations.java` defines all opcodes and registers their companion
(factory) objects. The opcodes span several categories:

**Protocol operations:**

| Opcode | Value | Class |
|---|---|---|
| `HEADER` | 0 | `Header` |
| `THEME` | 63 | `Theme` |
| `CLICK_AREA` | 64 | `ClickArea` |
| `ROOT_CONTENT_BEHAVIOR` | 65 | `RootContentBehavior` |
| `ROOT_CONTENT_DESCRIPTION` | 103 | `RootContentDescription` |
| `ACCESSIBILITY_SEMANTICS` | 250 | `CoreSemantics` |

**Draw operations:**

| Opcode | Value | Class |
|---|---|---|
| `DRAW_RECT` | 42 | `DrawRect` |
| `DRAW_TEXT_RUN` | 43 | `DrawText` |
| `DRAW_BITMAP` | 44 | `DrawBitmap` |
| `DRAW_CIRCLE` | 46 | `DrawCircle` |
| `DRAW_LINE` | 47 | `DrawLine` |
| `DRAW_ROUND_RECT` | 51 | `DrawRoundRect` |
| `DRAW_SECTOR` | 52 | `DrawSector` |
| `DRAW_TEXT_ON_PATH` | 53 | `DrawTextOnPath` |
| `DRAW_OVAL` | 56 | `DrawOval` |
| `DRAW_ARC` | 152 | `DrawArc` |
| `DRAW_PATH` | 124 | `DrawPath` |
| `DRAW_TWEEN_PATH` | 125 | `DrawTweenPath` |
| `DRAW_TEXT_ANCHOR` | 133 | `DrawTextAnchored` |
| `DRAW_BITMAP_SCALED` | 149 | `DrawBitmapScaled` |
| `DRAW_BITMAP_INT` | 66 | `DrawBitmapInt` |
| `DRAW_CONTENT` | 139 | `DrawContent` |
| `DRAW_TO_BITMAP` | 190 | `DrawToBitmap` |
| `DRAW_BITMAP_TEXT_ANCHORED` | 184 | `DrawBitmapTextAnchored` |

**Data operations:**

| Opcode | Value | Class |
|---|---|---|
| `DATA_TEXT` | 102 | `TextData` |
| `DATA_BITMAP` | 101 | `BitmapData` |
| `DATA_SHADER` | 45 | `ShaderData` |
| `DATA_PATH` | 123 | `PathData` |
| `DATA_FLOAT` | 80 | `FloatConstant` |
| `DATA_INT` | 140 | `IntegerConstant` |
| `DATA_LONG` | 148 | `LongConstant` |
| `DATA_BOOLEAN` | 143 | `BooleanConstant` |
| `DATA_FONT` | 189 | `FontData` |
| `DATA_BITMAP_FONT` | 167 | `BitmapFontData` |

**Matrix operations:**

| Opcode | Value | Class |
|---|---|---|
| `MATRIX_SCALE` | 126 | `MatrixScale` |
| `MATRIX_TRANSLATE` | 127 | `MatrixTranslate` |
| `MATRIX_SKEW` | 128 | `MatrixSkew` |
| `MATRIX_ROTATE` | 129 | `MatrixRotate` |
| `MATRIX_SAVE` | 130 | `MatrixSave` |
| `MATRIX_RESTORE` | 131 | `MatrixRestore` |
| `MATRIX_CONSTANT` | 186 | `MatrixConstant` |
| `MATRIX_FROM_PATH` | 181 | `MatrixFromPath` |
| `MATRIX_EXPRESSION` | 187 | `MatrixExpression` |
| `MATRIX_VECTOR_MATH` | 188 | `MatrixVectorMath` |

**Clipping operations:**

| Opcode | Value | Class |
|---|---|---|
| `CLIP_PATH` | 38 | `ClipPath` |
| `CLIP_RECT` | 39 | `ClipRect` |

**Paint operations:**

| Opcode | Value | Class |
|---|---|---|
| `PAINT_VALUES` | 40 | `PaintData` |

### 44.6.2 Draw Operation Detail: DrawText

`DrawText` demonstrates the variable-binding pattern used throughout:

```java
// frameworks/base/.../remotecompose/core/operations/DrawText.java
public class DrawText extends PaintOperation implements VariableSupport {
    int mTextID;
    float mX, mY;       // Source coordinates (may be NaN for variables)
    float mOutX, mOutY; // Resolved coordinates
    boolean mRtl;

    @Override
    public void updateVariables(RemoteContext context) {
        mOutX = Float.isNaN(mX) ? context.getFloat(Utils.idFromNan(mX)) : mX;
        mOutY = Float.isNaN(mY) ? context.getFloat(Utils.idFromNan(mY)) : mY;
    }

    @Override
    public void registerListening(RemoteContext context) {
        if (Float.isNaN(mX)) context.listensTo(Utils.idFromNan(mX), this);
        if (Float.isNaN(mY)) context.listensTo(Utils.idFromNan(mY), this);
    }
}
```

The NaN-encoding trick is clever: coordinate values that are `Float.NaN` with
specific bit patterns encode variable IDs. `Utils.idFromNan()` extracts the ID
from the NaN payload. This allows the same serialization format to hold both
literal values and variable references.

### 44.6.3 Bitmap Operations

`BitmapData` (opcode 101) loads a bitmap into the document state:

```java
public class BitmapData extends Operation
        implements SerializableToString, Serializable {
    public final int mImageId;
    int mImageWidth;
    int mImageHeight;
    short mType;      // Pixel format
    short mEncoding;  // Encoding (e.g. PNG-compressed vs. raw)
    @NonNull byte[] mBitmap; // Encoded bitmap bytes
    // ...
}
```

Multiple draw variants exist:

- `DrawBitmap`: Source/destination rect mapping
- `DrawBitmapInt`: Integer coordinates for pixel-perfect rendering
- `DrawBitmapScaled`: Scaled rendering with automatic fitting
- `DrawBitmapTextAnchored`: Text rendered from bitmap font glyphs

### 44.6.4 Path Operations

Paths are first-class objects in RemoteCompose:

| Operation | Description |
|---|---|
| `PathData` | Raw path coordinate data |
| `PathCreate` | Construct path from primitives |
| `PathAppend` | Append segments to existing path |
| `PathCombine` | Boolean operations on paths |
| `PathTween` | Interpolate between two paths |
| `PathExpression` | Dynamic path from expressions |
| `DrawPath` | Render a stored path |
| `DrawTweenPath` | Render an animated path transition |

### 44.6.5 Expression and Animation Operations

RemoteCompose supports data-driven rendering through expression operations:

| Opcode | Value | Description |
|---|---|---|
| `ANIMATED_FLOAT` | 81 | Animated float value |
| `COLOR_EXPRESSIONS` | 134 | Color computed from expressions |
| `FLOAT_LIST` | 147 | List of float values |
| `INTEGER_EXPRESSION` | 144 | Integer computed from expression |
| `TEXT_FROM_FLOAT` | 135 | Text generated from float value |
| `TEXT_MERGE` | 136 | Concatenate text values |
| `TEXT_LOOKUP` | 151 | Look up text by key |
| `TEXT_LOOKUP_INT` | 153 | Look up text by integer key |
| `DATA_MAP_LOOKUP` | 154 | Look up value in data map |
| `TOUCH_EXPRESSION` | 157 | Expression driven by touch input |

### 44.6.6 Haptic Feedback

The `HapticFeedback` operation (opcode 177) triggers device haptics from the
document:

```java
// frameworks/base/.../remotecompose/core/operations/HapticFeedback.java
public class HapticFeedback extends Operation {
    private int mHapticFeedbackType;

    @Override
    public void write(WireBuffer buffer) {
        apply(buffer, mHapticFeedbackType);
    }
}
```

The player-side `HapticSupport` class translates feedback type constants to
Android `HapticFeedbackConstants`.

### 44.6.7 Particle System

RemoteCompose includes a particle system for animated effects:

| Opcode | Value | Description |
|---|---|---|
| `PARTICLE_DEFINE` | 161 | Define particle emitter parameters |
| `PARTICLE_PROCESS` | 162 | Process particle simulation step |
| `PARTICLE_LOOP` | 163 | Loop particle rendering |
| `IMPULSE_START` | 164 | Trigger impulse animation |
| `IMPULSE_PROCESS` | 165 | Process impulse state |

### 44.6.8 Conditional and Control Flow

| Opcode | Value | Description |
|---|---|---|
| `CONDITIONAL_OPERATIONS` | 178 | Execute operations based on condition |
| `FUNCTION_DEFINE` | 168 | Define reusable function |
| `FUNCTION_CALL` | 166 | Call defined function |
| `DEBUG_MESSAGE` | 179 | Emit debug output |
| `WAKE_IN` | 191 | Schedule a repaint after delay |

---

## 44.7 RemoteCompose Layout and State

### 44.7.1 Layout System

RemoteCompose includes a full layout system with opcodes in the 200+ range:

**Layout containers:**

| Opcode | Value | Class | Description |
|---|---|---|---|
| `LAYOUT_ROOT` | 200 | `RootLayoutComponent` | Document root |
| `LAYOUT_CONTENT` | 201 | `LayoutComponentContent` | Content placeholder |
| `LAYOUT_BOX` | 202 | `BoxLayout` | Overlay layout (like FrameLayout) |
| `LAYOUT_FIT_BOX` | 176 | `FitBoxLayout` | Scale-to-fit layout |
| `LAYOUT_ROW` | 203 | `RowLayout` | Horizontal layout |
| `LAYOUT_COLUMN` | 204 | `ColumnLayout` | Vertical layout |
| `LAYOUT_CANVAS` | 205 | `CanvasLayout` | Free-form canvas |
| `LAYOUT_CANVAS_CONTENT` | 207 | `CanvasContent` | Canvas child |
| `LAYOUT_TEXT` | 208 | `TextLayout` | Text component |
| `LAYOUT_STATE` | 217 | `StateLayout` | State-driven layout |
| `LAYOUT_IMAGE` | 234 | `ImageLayout` | Image component |
| `LAYOUT_COLLAPSIBLE_ROW` | 230 | `CollapsibleRowLayout` | Collapsible horizontal |
| `LAYOUT_COLLAPSIBLE_COLUMN` | 233 | `CollapsibleColumnLayout` | Collapsible vertical |

**Structural operations:**

| Opcode | Value | Description |
|---|---|---|
| `COMPONENT_START` | 2 | Begin component definition |
| `CONTAINER_END` | 214 | End container scope |
| `LOOP_START` | 215 | Begin loop iteration |

The layout managers (in `operations/layout/managers/`) implement a measure-layout-draw
cycle similar to Android's `View` system but entirely within RemoteCompose.

### 44.7.2 Layout Managers

Each layout type has a corresponding manager class:

```
core/operations/layout/managers/
    BoxLayout.java
    CanvasLayout.java
    CollapsibleColumnLayout.java
    CollapsiblePriority.java
    CollapsibleRowLayout.java
    ColumnLayout.java
    CoreText.java
    FitBoxLayout.java
    FlowLayout.java
    ImageLayout.java
    LayoutManager.java
    RowLayout.java
    StateLayout.java
    TextLayout.java
    TextStyle.java
```

`LayoutManager` is the base class. Each manager implements:

- **Measurement**: Calculate intrinsic and constrained sizes
- **Layout**: Position children within the allocated space
- **Drawing**: Delegate to paint operations

### 44.7.3 Modifier System

Modifiers adjust component behavior without changing the layout type. They
are applied as a chain, similar to Jetpack Compose's modifier pattern:

**Dimension modifiers:**

| Opcode | Value | Class |
|---|---|---|
| `MODIFIER_WIDTH` | 16 | `WidthModifierOperation` |
| `MODIFIER_HEIGHT` | 67 | `HeightModifierOperation` |
| `MODIFIER_WIDTH_IN` | 231 | `WidthInModifierOperation` |
| `MODIFIER_HEIGHT_IN` | 232 | `HeightInModifierOperation` |

**Visual modifiers:**

| Opcode | Value | Class |
|---|---|---|
| `MODIFIER_BACKGROUND` | 55 | `BackgroundModifierOperation` |
| `MODIFIER_BORDER` | 107 | `BorderModifierOperation` |
| `MODIFIER_PADDING` | 58 | `PaddingModifierOperation` |
| `MODIFIER_CLIP_RECT` | 108 | `ClipRectModifierOperation` |
| `MODIFIER_ROUNDED_CLIP_RECT` | 54 | `RoundedClipRectModifierOperation` |
| `MODIFIER_GRAPHICS_LAYER` | 224 | `GraphicsLayerModifierOperation` |
| `MODIFIER_RIPPLE` | 229 | `RippleModifierOperation` |
| `MODIFIER_MARQUEE` | 228 | `MarqueeModifierOperation` |

**Layout modifiers:**

| Opcode | Value | Class |
|---|---|---|
| `MODIFIER_OFFSET` | 221 | `OffsetModifierOperation` |
| `MODIFIER_ZINDEX` | 223 | `ZIndexModifierOperation` |
| `MODIFIER_SCROLL` | 226 | `ScrollModifierOperation` |
| `MODIFIER_VISIBILITY` | 211 | `ComponentVisibilityOperation` |
| `MODIFIER_COLLAPSIBLE_PRIORITY` | 235 | `CollapsiblePriorityModifierOperation` |

**Interaction modifiers:**

| Opcode | Value | Class |
|---|---|---|
| `MODIFIER_CLICK` | 59 | `ClickModifierOperation` |
| `MODIFIER_TOUCH_DOWN` | 219 | `TouchDownModifierOperation` |
| `MODIFIER_TOUCH_UP` | 220 | `TouchUpModifierOperation` |
| `MODIFIER_TOUCH_CANCEL` | 225 | `TouchCancelModifierOperation` |
| `MODIFIER_DRAW_CONTENT` | 174 | `DrawContentOperation` |

**Action modifiers:**

| Opcode | Value | Class |
|---|---|---|
| `HOST_ACTION` | 209 | `HostActionOperation` |
| `HOST_METADATA_ACTION` | 216 | `HostActionMetadataOperation` |
| `HOST_NAMED_ACTION` | 210 | `HostNamedActionOperation` |
| `RUN_ACTION` | 236 | `RunActionOperation` |
| `VALUE_INTEGER_CHANGE_ACTION` | 212 | `ValueIntegerChangeActionOperation` |
| `VALUE_STRING_CHANGE_ACTION` | 213 | `ValueStringChangeActionOperation` |
| `VALUE_FLOAT_CHANGE_ACTION` | 222 | `ValueFloatChangeActionOperation` |

The `ComponentModifiers` class aggregates modifiers into a chain:

```
core/operations/layout/modifiers/ComponentModifiers.java
```

### 44.7.4 State and Variables

**VariableSupport interface:**

```java
// frameworks/base/.../remotecompose/core/VariableSupport.java
public interface VariableSupport {
    void registerListening(RemoteContext context);
    void updateVariables(RemoteContext context);
    void markDirty();
}
```

Operations that depend on runtime values implement `VariableSupport`. They
register interest in specific variable IDs via `context.listensTo(id, this)`.
When the variable changes, `updateVariables()` is called and the operation
recalculates its output values.

**TimeVariables:**

```java
// frameworks/base/.../remotecompose/core/TimeVariables.java
public class TimeVariables {
    public void updateTime(@NonNull RemoteContext context) {
        RemoteClock.TimeSnapshot snapshot = mClock.snapshot(null);

        context.loadFloat(RemoteContext.ID_OFFSET_TO_UTC,
                snapshot.getOffsetSeconds());
        context.loadFloat(RemoteContext.ID_CONTINUOUS_SEC,
                snapshot.getContinuousSeconds());
        context.loadInteger(RemoteContext.ID_EPOCH_SECOND,
                snapshot.getEpochSeconds());
        context.loadFloat(RemoteContext.ID_TIME_IN_SEC, snapshot.getTimeInSec());
        context.loadFloat(RemoteContext.ID_TIME_IN_MIN, snapshot.getTimeInMin());
        context.loadFloat(RemoteContext.ID_TIME_IN_HR, snapshot.getHour());
        context.loadFloat(RemoteContext.ID_CALENDAR_MONTH, snapshot.getMonth());
        context.loadFloat(RemoteContext.ID_DAY_OF_MONTH, snapshot.getDayOfMonth());
        context.loadFloat(RemoteContext.ID_WEEK_DAY, snapshot.getDayOfWeek());
        context.loadFloat(RemoteContext.ID_DAY_OF_YEAR, snapshot.getDayOfYear());
        context.loadFloat(RemoteContext.ID_YEAR, snapshot.getYear());
        context.loadFloat(RemoteContext.ID_API_LEVEL,
                CoreDocument.getDocumentApiLevel() + CoreDocument.BUILD);
    }
}
```

This enables clock-face widgets and time-dependent animations without any
Binder round-trips -- the player locally updates time variables and repaints.

**Named Variables:**

The `NamedVariable` operation (opcode 137) associates a human-readable name
with a variable ID and type. The types are:

- `STRING_TYPE` (0)
- `FLOAT_TYPE` (1)
- `COLOR_TYPE` (2)
- `IMAGE_TYPE` (3)
- `INT_TYPE` (4)
- `LONG_TYPE` (5)
- `FLOAT_ARRAY_TYPE` (6)

This allows hosts to discover and set document variables by name.

**RemoteComposeState data maps:**

The state uses efficient specialized maps:

```java
private final IntFloatMap mFloatMap = new IntFloatMap();
private final IntIntMap mIntegerMap = new IntIntMap();
private final IntIntMap mColorMap = new IntIntMap();
private final IntMap<DataMap> mDataMapMap = new IntMap<>();
```

Override flags (`mColorOverride[]`, `mFloatOverride[]`, etc.) track which values
the host set and which values the document itself set.

### 44.7.5 Serialization

**WireBuffer encoding:**

Each operation writes itself to the `WireBuffer`:

1. `buffer.start(opcode)` -- writes the 1-byte opcode
2. Operation-specific data (primitives, strings, byte arrays)
3. No explicit end marker -- the reader knows each operation's exact format

**Serializable interface:**

```java
// frameworks/base/.../remotecompose/core/serialize/Serializable.java
public interface Serializable {
    // serialize to a MapSerializer for JSON/debug output
}
```

**SerializeTags:**

```java
// frameworks/base/.../remotecompose/core/serialize/SerializeTags.java
// Tag constants for map-based serialization format
```

**MapSerializer:**

```java
// frameworks/base/.../remotecompose/core/serialize/MapSerializer.java
public interface MapSerializer {
    MapSerializer addType(String type);
    MapSerializer addFloatExpressionSrc(String key, float[] value);
    MapSerializer addIntExpressionSrc(String key, int[] value, int mask);
    MapSerializer addPath(String key, float[] path);
    // ... other typed add methods
}
```

The `MapSerializer` provides a structured serialization format for debugging,
testing, and potential JSON export of documents.

### 44.7.6 Document Flow

```mermaid
flowchart TD
    A[RemoteComposeBuffer] -->|"Provider builds"| B[Write operations to WireBuffer]
    B --> C[Serialize to byte array]
    C --> D[Embed in DrawInstructions]
    D --> E[Transport via RemoteViews/Binder]
    E --> F[RemoteDocument.new]
    F --> G[CoreDocument.initFromBuffer]
    G --> H[Parse operations from WireBuffer]
    H --> I[Build operation list]
    I --> J[initializeContext loads resources]
    J --> K[paint executes operations]
    K --> L[PaintContext renders to Canvas]
```

---

## 44.8 RemoteCompose Player

The `player/` directory provides the Android-specific rendering implementation.

### 44.8.1 RemoteComposePlayer

`RemoteComposePlayer` (in `player/RemoteComposePlayer.java`) extends `FrameLayout`
and is the primary widget for rendering RemoteCompose documents:

```java
// frameworks/base/.../remotecompose/player/RemoteComposePlayer.java
public class RemoteComposePlayer extends FrameLayout
        implements RemoteContextActions {

    private RemoteComposeView mInner;
    private StateUpdater mStateUpdater;
    private final ThemeSupport mThemeSupport = new ThemeSupport();
    private final SensorSupport mSensorsSupport = new SensorSupport();
    private final HapticSupport mHapticSupport = new HapticSupport();

    // Version compatibility check
    private static final int MAX_SUPPORTED_MAJOR_VERSION = MAJOR_VERSION;
    private static final int MAX_SUPPORTED_MINOR_VERSION = MINOR_VERSION;

    // Theme constants
    public static final int THEME_UNSPECIFIED = Theme.UNSPECIFIED;
    public static final int THEME_LIGHT = Theme.LIGHT;
    public static final int THEME_DARK = Theme.DARK;
}
```

Key capabilities:

- **Document loading**: `setDocument()` or `setPreparedDocument()` (for async)
- **Theme support**: Light/dark theme switching
- **Sensor integration**: Accelerometer, gyroscope values as variables
- **Haptic feedback**: Translate document haptic requests to device vibrations
- **Touch handling**: Propagate touch events to document components
- **Scroll support**: `showOnScreen()`, `scrollByOffset()`, `scrollDirection()`
- **Click handling**: `performClick()` routes to document click areas

### 44.8.2 RemoteDocument

`RemoteDocument` (in `player/RemoteDocument.java`) is the public API for
loading documents:

```java
// frameworks/base/.../remotecompose/player/RemoteDocument.java
public class RemoteDocument {
    private @NonNull CoreDocument mDocument;

    public RemoteDocument(@NonNull byte[] inputStream) {
        this(new ByteArrayInputStream(inputStream), RemoteClock.SYSTEM);
    }

    public RemoteDocument(@NonNull InputStream inputStream,
            @NonNull RemoteClock clock) {
        mDocument = new CoreDocument(clock);
        RemoteComposeBuffer buffer = RemoteComposeBuffer.fromInputStream(inputStream);
        mDocument.initFromBuffer(buffer);
    }

    public void paint(@NonNull RemoteContext context, int theme) {
        mDocument.paint(context, theme);
    }

    public int needsRepaint() {
        return mDocument.needsRepaint(); // -1 = no, 0 = ASAP, >0 = delay ms
    }

    public boolean canBeDisplayed(int majorVersion, int minorVersion,
            long capabilities) {
        return mDocument.canBeDisplayed(majorVersion, minorVersion, capabilities);
    }
    // ...
}
```

### 44.8.3 PreparedDocument and Async Loading

For smooth UI, documents can be prepared on a background thread:

```java
public class RemoteComposePlayer extends FrameLayout {
    public PreparedDocument prepareDocument(RemoteDocument doc) {
        // Parse and initialize on background thread
        // Returns PreparedDocument that can be set on UI thread
    }

    public void setPreparedDocument(PreparedDocument doc) {
        // Apply pre-initialized document on UI thread (fast)
    }
}
```

This maps to the `SetDrawInstructionAction.initActionAsync()` path in RemoteViews.

### 44.8.4 AndroidPaintContext

`AndroidPaintContext` (in `player/platform/AndroidPaintContext.java`) is the
concrete `PaintContext` implementation for Android:

```java
// frameworks/base/.../player/platform/AndroidPaintContext.java
public class AndroidPaintContext extends PaintContext {
    Paint mPaint = new Paint();
    // Maps to android.graphics.Canvas operations:
    // - drawBitmap -> canvas.drawBitmap()
    // - drawRect -> canvas.drawRect()
    // - drawText -> canvas.drawTextRun()
    // - drawPath -> canvas.drawPath()
    // - clipRect -> canvas.clipRect()
    // - save/restore -> canvas.save()/restore()
    // Supports:
    // - LinearGradient, RadialGradient, SweepGradient, BitmapShader
    // - RuntimeShader (AGSL/SkSL)
    // - Custom fonts via FontFamily/FontVariationAxis
    // - RenderEffect, BlendMode, PorterDuff
}
```

### 44.8.5 Platform Support Classes

The `player/platform/` directory contains Android integration classes:

| Class | Role |
|---|---|
| `RemoteComposeView` | Custom View that draws the CoreDocument |
| `AndroidRemoteContext` | Android implementation of RemoteContext |
| `AndroidPaintContext` | Canvas-based PaintContext implementation |
| `ThemeSupport` | Resolves Android theme attributes to RemoteCompose values |
| `SensorSupport` | Feeds device sensor data into document variables |
| `HapticSupport` | Translates haptic feedback requests |
| `FloatsToPath` | Converts float arrays to android.graphics.Path |
| `ClickAreaView` | Transparent view overlays for click detection |
| `RemotePreparedDocument` | Async-prepared document holder |
| `AndroidRcPlatformServices` | Platform service resolution |
| `AndroidComputedTextLayout` | Text measurement using Android APIs |
| `SettingsRetriever` | System settings access |

### 44.8.6 Accessibility

The `player/accessibility/` directory implements accessibility support:

| Class | Role |
|---|---|
| `RemoteComposeTouchHelper` | `ExploreByTouchHelper` implementation |
| `PlatformRemoteComposeTouchHelper` | Platform-specific touch accessibility |
| `CoreDocumentAccessibility` | Extract semantic tree from CoreDocument |
| `RemoteComposeDocumentAccessibility` | Public accessibility API |
| `RemoteComposeAccessibilityRegistrar` | Register with accessibility framework |
| `SemanticNodeApplier` | Apply semantics to accessibility nodes |
| `AndroidPlatformSemanticNodeApplier` | Android-specific node population |

The accessibility layer traverses the document's component tree and exposes
semantic information (content descriptions, click actions, scroll state) through
Android's `AccessibilityNodeInfo` framework.

### 44.8.7 State Management

The `player/state/` directory contains:

| Class | Role |
|---|---|
| `StateUpdater` | Interface for external state injection |
| `StateUpdaterImpl` | Default implementation |

State updates allow the host to inject values (e.g., weather data, notification
counts) into document variables without rebuilding the document.

### 44.8.8 Rendering Pipeline

```mermaid
sequenceDiagram
    participant Host as Host (Launcher)
    participant Player as RemoteComposePlayer
    participant View as RemoteComposeView
    participant Doc as CoreDocument
    participant PC as AndroidPaintContext

    Host->>Player: setDocument(remoteComposeDoc)
    Player->>View: setDocument(coreDoc)
    View->>Doc: initializeContext(remoteContext)
    Doc->>Doc: Load bitmaps, fonts, paths

    Note over View: onDraw() triggered

    View->>Doc: paint(remoteContext, theme)
    Doc->>Doc: updateTime(timeVariables)
    Doc->>Doc: evaluateExpressions()

    loop For each Operation
        Doc->>PC: operation.paint(paintContext)
        PC->>PC: canvas.draw*(...)
    end

    alt Has Layout Components
        Doc->>Doc: measure(width, height)
        Doc->>Doc: layout(0, 0, width, height)
        Doc->>Doc: drawComponents(paintContext)
    end

    PC-->>View: Canvas rendered
    View-->>Host: Display updated

    alt needsRepaint() >= 0
        View->>View: postInvalidateDelayed(delay)
    end
```

---

## 44.9 Launcher3 Widget Integration

The Launcher3 app (in `packages/apps/Launcher3/`) is the primary widget host on
most Android devices. Its widget integration layer handles discovery, pinning,
resizing, and lifecycle management.

### 44.9.1 Key Widget Classes

| Class | Path | Role |
|---|---|---|
| `LauncherWidgetHolder` | `widget/LauncherWidgetHolder.kt` | AppWidgetHost wrapper for background execution |
| `LauncherAppWidgetHostView` | `widget/LauncherAppWidgetHostView.kt` | Custom host view with long-press, auto-advance |
| `WidgetManagerHelper` | `widget/WidgetManagerHelper.java` | AppWidgetManager wrapper |
| `PendingAddWidgetInfo` | `widget/PendingAddWidgetInfo.java` | Widget being added (not yet bound) |
| `PendingAppWidgetHostView` | `widget/PendingAppWidgetHostView.java` | Placeholder during widget load |
| `WidgetHostViewLoader` | `widget/WidgetHostViewLoader.java` | Async widget loading |
| `WidgetAddFlowHandler` | `widget/WidgetAddFlowHandler.java` | Widget add/configure flow |
| `LauncherAppWidgetProviderInfo` | `widget/LauncherAppWidgetProviderInfo.java` | Extended provider info |
| `DatabaseWidgetPreviewLoader` | `widget/DatabaseWidgetPreviewLoader.java` | Preview image loading |
| `LocalColorExtractor` | `widget/LocalColorExtractor.java` | Dynamic theme color extraction |

### 44.9.2 LauncherWidgetHolder

`LauncherWidgetHolder` wraps `ListenableAppWidgetHost` to run widget operations on
a background thread:

```kotlin
// packages/apps/Launcher3/src/com/android/launcher3/widget/LauncherWidgetHolder.kt
class LauncherWidgetHolder @AssistedInject constructor(
    @Assisted("UI_CONTEXT") private val context: Context,
    hostProvider: WidgetHostProvider,
    private val viewFactory: LauncherAppWidgetHostView.Factory,
) {
    private val widgetHost: ListenableAppWidgetHost = hostProvider.host
    val views = SparseArray<LauncherAppWidgetHostView>()
    @VisibleForTesting val flags = AtomicInteger(FLAG_STATE_IS_NORMAL)

    companion object {
        const val APPWIDGET_HOST_ID: Int = 1024
        const val FLAG_LISTENING: Int = 1
        const val FLAG_STATE_IS_NORMAL: Int = 1 shl 1
        const val FLAG_ACTIVITY_STARTED: Int = 1 shl 2
        private val FLAGS_SHOULD_LISTEN: Int = FLAG_STATE_IS_NORMAL or FLAG_ACTIVITY_STARTED
    }
}
```

The flag system ensures listening happens only when the launcher is started
and in normal state. Overview mode and stopped activity states do not listen.

### 44.9.3 LauncherAppWidgetHostView

`LauncherAppWidgetHostView` extends the framework's `AppWidgetHostView` directly
with launcher-specific features:

```kotlin
// packages/apps/Launcher3/.../widget/LauncherAppWidgetHostView.kt
open class LauncherAppWidgetHostView(context: Context) :
    AppWidgetHostView(context),
    TouchCompleteListener,
    OnLongClickListener,
    UpdateDeferrableView,
    Poppable,
    CustomTouchDelegate,
    DraggableView,
    Reorderable {

    private val longPressHelper = CheckLongPressHelper(this, this)
    private var isScrollable = false
    private var deferUpdatesUntilMillis: Long = 0
    var lastRemoteViews: RemoteViews? = null
        private set

    companion object {
        private const val ADVANCE_INTERVAL: Long = 20000 // 20 seconds
        private const val ADVANCE_STAGGER: Long = 250    // 250ms stagger
        private const val UPDATE_LOCK_TIMEOUT_MILLIS: Long = 1000
    }
}
```

Key features:

- **Long-press handling**: `CheckLongPressHelper` detects long-press for
  widget resizing or removal
- **Auto-advance**: Widgets like `StackView` are auto-advanced every 20 seconds
  with 250ms stagger between widgets
- **Update deferral**: During animations or transitions, updates are deferred
  for up to 1 second to prevent visual glitches
- **Color resources**: `setColorResources()` applies dynamic theme colors
- **Scrollability detection**: Tracks whether the widget contains scrollable content

### 44.9.4 Widget Picker

The picker data layer (in `widget/picker/`) supplies the model behind the
widget-picker UI:

| Class | Path | Role |
|---|---|---|
| `WidgetPickerDataProvider` | `widget/picker/model/WidgetPickerDataProvider.kt` | Provides `WidgetPickerData` to the widget picker, app-specific picker, and widgets shortcut |
| `WidgetPickerData` | `widget/picker/model/data/WidgetPickerData.kt` | Snapshot of the widget entries shown in the picker |
| `WidgetPreviewContainerSize` | `widget/picker/util/WidgetPreviewContainerSize.kt` | Preview container size in grid spans |
| `WidgetPreviewContainerSizes` | `widget/picker/util/WidgetPreviewContainerSizes.kt` | Preview container size presets per device profile |

### 44.9.5 Widget Pinning Flow

When a user adds a widget:

#### Launcher3 widget pinning sequence

```mermaid
sequenceDiagram
    participant User
    participant Picker as Widget Picker
    participant Holder as LauncherWidgetHolder
    participant AWS as AppWidgetService
    participant ConfigAct as Config Activity

    User->>Picker: Select widget
    Picker->>Holder: allocateAppWidgetId()
    Holder->>AWS: allocateAppWidgetId()
    AWS-->>Holder: appWidgetId
    Holder->>AWS: bindAppWidgetIdIfAllowed(id, provider)

    alt Has Configuration Activity
        Holder->>ConfigAct: startActivityForResult
        ConfigAct-->>Holder: RESULT_OK + configured
    end

    Holder->>Holder: createView(context, id, info)
    Note over Holder: Creates LauncherAppWidgetHostView
    Holder->>Holder: Add to workspace CellLayout
    Holder->>AWS: Provider sends initial RemoteViews
    AWS->>Holder: updateAppWidget(id, views)
    Holder->>Holder: Apply RemoteViews to host view
```

### 44.9.6 Widget Resizing

Widget resizing involves:

1. User enters resize mode (long-press then tap resize handle)
2. `AppWidgetResizeFrame` draws the resize handles
3. User drags to new size
4. Launcher calculates new cell dimensions
5. Calls `AppWidgetManager.updateAppWidgetOptions()` with new size bundle
6. Service sends `ACTION_APPWIDGET_OPTIONS_CHANGED` to provider
7. Provider rebuilds RemoteViews for new size (or uses sized RemoteViews)

### 44.9.7 Widget Utilities

| Class | Purpose |
|---|---|
| `WidgetSizes` | Calculate widget sizes from grid cells |
| `WidgetSizeHandler` | Handle widget size option updates |
| `WidgetDragScaleUtils` | Scale calculations during drag |

---

## 44.10 Android 17 Widget Changes

The widget stack received several incremental but consequential changes in
Android 17. They are gated behind flags in
`frameworks/base/core/java/android/appwidget/flags.aconfig`, which is the
authoritative list of what is in flight for the platform. This section covers the
ones that change the developer-visible contract or the rendering pipeline.

### 44.10.1 Connected-Display Awareness

More devices now use external and connected displays. A widget needs to know
*which* display it renders on, so that it can size itself and read the correct
`DisplayMetrics`. Android 17 adds this under the `widget_display_changes` flag
(`FLAG_WIDGET_DISPLAY_CHANGES`).

The framework exposes a new option key on the widget's option bundle,
`AppWidgetManager.OPTION_APPWIDGET_DISPLAY_ID`
(`frameworks/base/core/java/android/appwidget/AppWidgetManager.java:268`):

```java
// frameworks/base/core/java/android/appwidget/AppWidgetManager.java
@FlaggedApi(Flags.FLAG_WIDGET_DISPLAY_CHANGES)
public static final String OPTION_APPWIDGET_DISPLAY_ID = "appWidgetDisplayId";
```

`AppWidgetHostView` populates this key whenever it pushes new size options to the
service, reading its own attached display
(`frameworks/base/core/java/android/appwidget/AppWidgetHostView.java:442`):

```java
// frameworks/base/core/java/android/appwidget/AppWidgetHostView.java
if (widgetDisplayChanges() && getDisplay() != null) {
    options.putInt(AppWidgetManager.OPTION_APPWIDGET_DISPLAY_ID,
            getDisplay().getDisplayId());
}
```

A provider can read `OPTION_APPWIDGET_DISPLAY_ID` from the options bundle. It can
hand the id to `DisplayManager.getDisplay(int)` to recover the `Display` and its
density. Then it can build appropriately scaled `RemoteViews`. Before this change a widget
moved to a secondary display could only infer sizing from the min/max width and
height extras.

The same flag also gates the public complex-unit padding overload,
`setViewPadding(int, float, float, float, float, int)`
(`frameworks/base/core/java/android/widget/RemoteViews.java:7673`). It lets a
provider express padding in any `TypedValue.COMPLEX_UNIT_*` (such as `COMPLEX_UNIT_DIP`).
Padding does not have to use a pixel `ViewPaddingAction`. This matters precisely
because pixel values do not survive a move between displays of different densities.

### 44.10.2 Persisting RemoteViews Previews to Protobuf

Generated previews (Section 44.2.8) are `RemoteViews` snapshots of widget content
shown in the picker. To persist a live `RemoteViews` parcel across reboots is
fragile, because a `Parcel` is not a stable on-disk format. Android 17 adds a stable
protobuf representation under the `remote_views_proto` flag
(`FLAG_REMOTE_VIEWS_PROTO`).

The wire format is defined in
`frameworks/base/core/proto/android/widget/remoteviews.proto` as the
`RemoteViewsProto` message. The encode/decode logic lives in a dedicated
companion,
`frameworks/base/core/java/android/widget/RemoteViewsSerializers.java`. `RemoteViews`
itself gains two flagged methods
(`frameworks/base/core/java/android/widget/RemoteViews.java:10819` and `:10891`):

```java
// frameworks/base/core/java/android/widget/RemoteViews.java
@FlaggedApi(FLAG_REMOTE_VIEWS_PROTO)
public void writePreviewToProto(@NonNull Context context, ProtoOutputStream out) { ... }

@FlaggedApi(FLAG_REMOTE_VIEWS_PROTO)
public static RemoteViews createPreviewFromProto(Context context, ProtoInputStream in)
        throws Exception { ... }
```

Unlike a `Parcel`, the proto encodes resource *names* rather than raw integer
resource IDs (for example `out.write(RemoteViewsProto.LAYOUT_ID, ...)` writes the
resource name). So a preview survives an APK update that reshuffles resource ID
allocation. The `.proto` carries an explicit `Next tag` marker and documents that
deleted fields must be `reserved`. This signals that the format is intended to be
durable and forward-compatible. `RemoteViewsSerializers` knows how to round-trip
`CharSequence` spans, `ColorStateList`, `Icon`, and `BlendMode` through the same
proto schema.

### 44.10.3 Querying Engagement Events

Section 44.1.5 introduced `AppWidgetEvent`. Android 17 closes the loop with a
provider-facing read API, `AppWidgetManager.queryAppWidgetEvents()`
(`frameworks/base/core/java/android/appwidget/AppWidgetManager.java:1651`), still
flagged under `engagement_metrics`:

```java
// frameworks/base/core/java/android/appwidget/AppWidgetManager.java
@FlaggedApi(Flags.FLAG_ENGAGEMENT_METRICS)
@NonNull
public List<AppWidgetEvent> queryAppWidgetEvents(long beginTime, long endTime) {
    ParceledListSlice<AppWidgetEvent> events = mService.queryAppWidgetEvents(
            mPackageName, beginTime, endTime);
    return events != null ? events.getList() : Collections.emptyList();
}
```

The method returns only events for widgets provided by the calling package and
requires no more permission. Events are retained by the system for only a few
days. The host side feeds the pipeline. `AppWidgetHost.reportAllWidgetEvents()`
(`frameworks/base/core/java/android/appwidget/AppWidgetHost.java:654`) flushes
collected `AppWidgetEvent`s to the service. The service forwards them to
`UsageStatsManager`. It also triggers periodic collection through
`ReportWidgetEventsJob`
(`frameworks/base/services/appwidget/java/com/android/server/appwidget/ReportWidgetEventsJob.java`).

### 44.10.4 List Setters and Smaller System Corner Radius

Two smaller refinements round out the release:

- **`setCharSequenceList()`** — a new generic setter
  (`frameworks/base/core/java/android/widget/RemoteViews.java:8304`) that invokes a
  view method that takes a single `List<CharSequence>` argument. The action serializes
  the list with `Parcel.writeCharSequenceList()`. Under `remote_views_proto`, the
  list round-trips through `writeCharSequenceListToProto()`. This fills a long-standing
  gap: only scalar `CharSequence` setters were reachable through reflection.

- **Smaller default widget corner radius** — the `use_smaller_app_widget_system_radius`
  flag (fixed read-only) changes the system-provided background radius from 28dp to
  24dp. The two values coexist in
  `frameworks/base/core/res/res/values/dimens.xml:1112-1113`. Each is tagged with the
  feature flag, so the resource resolves to the right value at runtime:

```xml
<!-- frameworks/base/core/res/res/values/dimens.xml -->
<dimen name="system_app_widget_background_radius"
    android:featureFlag="!android.appwidget.flags.use_smaller_app_widget_system_radius">28dp</dimen>
<dimen name="system_app_widget_background_radius"
    android:featureFlag="android.appwidget.flags.use_smaller_app_widget_system_radius">24dp</dimen>
```

### 44.10.5 New Widget Categories and App-Lock Removal

`AppWidgetProviderInfo` gains `WIDGET_CATEGORY_NOT_KEYGUARD` (value 8,
`frameworks/base/core/java/android/appwidget/AppWidgetProviderInfo.java:120`),
gated by the `not_keyguard_category` flag. A provider tags a widget with this
category to declare that the widget should be offered everywhere *except* the
keyguard. This is a cleaner contract than the previous all-or-nothing
`WIDGET_CATEGORY_KEYGUARD`.

On the service side, the `app_lock_widget_removal` flag wires
`AppWidgetServiceImpl`
(`frameworks/base/services/appwidget/java/com/android/server/appwidget/AppWidgetServiceImpl.java`)
to remove widgets that belong to packages placed under an app lock. So the content
of a locked app is not left exposed on the home screen.

## 44.11 Android 17 RemoteCompose Changes

RemoteCompose continues to be the fastest-moving part of this subsystem. By Android
17 QPR2, the in-tree package grew to 343 Java files. The document format version
also advanced across the Android 17 cycle.

### 44.11.1 Document Version Bump

`CoreDocument`
(`frameworks/base/core/java/com/android/internal/widget/remotecompose/core/CoreDocument.java:85-90`)
now declares `MINOR_VERSION = 5` and `DOCUMENT_API_LEVEL = 11`:

```java
// frameworks/base/core/java/com/android/internal/widget/remotecompose/core/CoreDocument.java
public static final int MAJOR_VERSION = 1;
public static final int MINOR_VERSION = 5;
public static final int PATCH_VERSION = 0;
public static final int DOCUMENT_API_LEVEL = 11;
```

Android 16 shipped `MINOR_VERSION = 2` and `DOCUMENT_API_LEVEL = 8`, and Android
17 r1 bumped those to `3` and `9`. Android 17 QPR2 advances them to `5` and `11`.
This release also adds dp-based density mode (`DENSITY_BEHAVIOR_DP`) and layout
optimization bitmask flags (`OPTIMIZATION_MEASURE_CACHE` through `OPTIMIZATION_ALL`)
in `CoreDocument.java:108-130`.

The API level is the contract a player advertises and a document requires. A player
exposes its supported level through the `ID_API_LEVEL` time variable
(`TimeVariables.updateTime()` loads `DOCUMENT_API_LEVEL + BUILD`). A document
gates operations on it via `WireBuffer.mValidOperations[]` (Section 44.5.4).

When a host player advertises level 11, documents built against older levels
still load. The reason is the `canBeDisplayed()` check
(`frameworks/base/core/java/com/android/internal/widget/remotecompose/player/RemoteDocument.java`,
delegating to `CoreDocument`). It compares the major and minor versions of the
document and player before painting. (The required-capability bitmask parameter
remains unused, so the player passes `0L`.)

### 44.11.2 Continued Growth of the Operation Set

The operation registry in
`frameworks/base/core/java/com/android/internal/widget/remotecompose/core/Operations.java`
keeps opcode assignments stable across versions. The draw, data, matrix,
modifier, and layout opcodes documented in Sections 44.6 and 44.7 remain intact.
Opcode numbers are never reused, so older players reject unknown operations
instead of misinterpreting them.

New capabilities append new opcodes and bump `MINOR_VERSION`. Version 1.5 adds
`MODIFIER_MULTI_CLICK` (83), `MODIFIER_ALIGN_BY` (237), `LAYOUT_COMPUTE` (238),
and `SKIP` (241) (`Operations.java:388-421`). It also adds `SoundSupport` and
`TypefaceResolver` in `player/platform/`.

---

## 44.12 Android 17 QPR2 RemoteViews, RemoteCompose, and XR Updates

Android 17 QPR2 (`CP4A.261205.010`, SDK `37.2`) hardens `RemoteCompose` size and
nesting boundaries. It also adds public `DrawInstructions` extraction APIs for XR,
player replacement, and `ImageCache` unification.

### 44.12.1 Strict RemoteCompose Limits (`enforce_remote_compose_limits`)

The `android.appwidget.flags.enforce_remote_compose_limits` flag
(`frameworks/base/core/java/android/appwidget/flags.aconfig:109-117`) is enabled
read-only in `cp4a` (`build/release/aconfig/cp4a/android.appwidget.flags/enforce_remote_compose_limits_flag_values.textproto`).
It prevents combining `DrawInstructions` payloads with traditional XML-based
`RemoteViews` in the same hierarchy (`RemoteViews.java:6285-6291,6335-6339,6752-6781`):

- **No nested views in either direction**: `validateNestedViews()` throws
  `IllegalArgumentException` if `addView()` or `addStableView()` nests XML
  `RemoteViews` inside `DrawInstructions`, or vice versa (`RemoteViews.java:6905-6916`).
- **No collections**: `RemoteCollectionItems.Builder.addItem()` and
  `setRemoteAdapter()` reject `RemoteViews` backed by `DrawInstructions`
  (`RemoteViews.java:7555,7610,10498-10502`).
- **Uniform responsive layouts**: `RemoteViews(landscape, portrait)` and
  `RemoteViews(Map<SizeF, RemoteViews>)` require all variants to use either
  `DrawInstructions` or XML layouts (`RemoteViews.java:6285-6291,6335-6339`).

On the system-server side, `AppWidgetServiceImpl.ensureWidgetViewsMemoryLimitLocked()`
enforces a 21 MB total cap (`AppWidgetServiceImpl.java:213-216,3113-3125`). That
limit combines `MAX_REMOTE_COMPOSE_INSTRUCTIONS_SIZE` (1 MB) and
`MAX_REMOTE_COMPOSE_IMAGE_SIZE` (20 MB) into `MAX_REMOTE_COMPOSE_SIZE`. It sums
byte-array lengths via `RemoteViews.estimateDrawInstructionsMemoryUsage()`
(`RemoteViews.java:6852-6868`) and rejects oversized updates with
`IllegalArgumentException`.

### 44.12.2 Replaceable `RemoteComposePlayer` and AAOS Integration

The `android.appwidget.flags.replaceable_remote_compose_player` flag
(`frameworks/base/core/java/android/appwidget/flags.aconfig:102-107`) is enabled
read-write in `trunk_staging`, while remaining unenabled in `cp4a`. When
enabled, `RemoteViews.getLayoutId()` returns
`com.android.internal.R.layout.remote_compose_player` (`RemoteViews.java:6732-6733`)
instead of instantiating `RemoteComposePlayer` directly inside
`inflateViewInternal()` (`RemoteViews.java:8685-8700`).

The `remote_compose_player.xml` layout (`frameworks/base/core/res/res/layout/remote_compose_player.xml`)
declares `<com.android.internal.widget.remotecompose.player.RemoteComposePlayer>`.
Because `RemoteComposePlayer` carries `@RemoteView` (`RemoteComposePlayer.java:87`),
it passes `INFLATER_FILTER`. Hosts can supply a custom `LayoutInflater.Factory2` via
`@Hide RemoteViews.setLayoutInflaterFactory()` (`RemoteViews.java:516`) to substitute a
specialized player subclass. Alternatively, a wrapped `LAYOUT_INFLATER_SERVICE` can
supply a `LayoutInflater.Factory`, `LayoutInflater.Factory2`, or `setPrivateFactory()` hook.

AAOS uses this hook in `packages/services/Car/` and `packages/apps/Car/Launcher/`:

- **`CarRemoteComposePlayer`**: Defined in `car-builtin-lib`
  (`packages/services/Car/car-builtin-lib/src/android/car/builtin/remotecompose/CarRemoteComposePlayer.java:46-47`),
  it subclasses `RemoteComposePlayer` with `@RemoteView` and emits document
  lifecycle callbacks through `CarRemoteComposeDocumentBridge`.
- **`CarRemoteComposeApplier`**: Defined in `car-lib`
  (`packages/services/Car/car-lib/src/android/car/widget/remotecompose/CarRemoteComposeApplier.java:40-115`)
  under `@FlaggedApi(Flags.FLAG_REPLACEABLE_REMOTE_COMPOSE_PLAYER)`. Its
  `createContext()` wraps `LayoutInflater` with a private `Factory2` that swaps
  `RemoteComposePlayer` for `CarRemoteComposePlayerFactory.createPlayer()`,
  attaching `OemTokenSupport` and `CarPropertySupport` for VHAL properties.
- **`CarAppWidgetHostView`**: Wraps the inflation context with
  `CarRemoteComposeApplier.createContext()` before calling `remoteViews.apply()`
  (`packages/apps/Car/Launcher/app/src/com/android/car/carlauncher/widgets/CarAppWidgetHostView.java:216-219`).

### 44.12.3 Icon-Backed `ImageCache` and Personal Context Visualizations

QPR2 unifies `RemoteViews` image handling by replacing `BitmapCache` and
`BitmapReflectionAction` with `ImageCache` (`RemoteViews.java:2510-2676`),
`LocalImage` (`RemoteViews.java:2682-2780`), and `ImageReflectionAction`
(`IMAGE_REFLECTION_ACTION_TAG = 12`, `RemoteViews.java:2782-2852`). Both
`setBitmap()` and `setIcon()` store deduplicated `LocalImage` entries, and
`RemoteViewsProto.ImageCache` (`frameworks/base/core/proto/android/widget/remoteviews.proto:62-67`)
serializes `Icon` caches for persistent previews while decoding legacy
`BITMAP_CACHE` blobs on read. For providers targeting Android 17 (`CINNAMON_BUN`),
`AppWidgetServiceImpl` counts both converted bitmaps and `Icon` bitmap memory
under `ENFORCE_WIDGET_TOTAL_MEMORY_LIMIT` (`AppWidgetServiceImpl.java:196-198,3127-3134`).

In parallel, personal-context embedded visualizations move from raw `View`
objects to `RemoteViews`. Under `android.service.personalcontext.public_apis`
and `surface_based_workflows` (both enabled read-only in `cp4a`), privileged
understanders implement `InsightVisualizerSession.createRemoteViewsForHints()`
(`frameworks/base/core/java/android/service/personalcontext/embedded/InsightVisualizerSession.java:60-62,135-137`).
Interactive views attach click and long-click insight metadata using
`@SystemApi` `VisualizerViewAction` (`VisualizerViewAction.java:50-52,97-145`).
SystemUI's `VisualizerViewHostService` (`frameworks/base/packages/SystemUI/src/com/android/systemui/personalcontext/VisualizerViewHostService.kt:68,291-303,434-489`)
applies those `RemoteViews` inside a `SurfaceControlViewHost` and intercepts
clicks through a custom `RemoteViews.InteractionHandler`.

### 44.12.4 Public XR Widget Draw-Instruction APIs (`xr_widgets_support`)

The exported `android.appwidget.flags.xr_widgets_support` flag
(`frameworks/base/core/java/android/appwidget/flags.aconfig:127-133`) is enabled
read-only in `cp4a` (`build/release/aconfig/cp4a/android.appwidget.flags/xr_widgets_support_flag_values.textproto`).
It promotes two public getters into `frameworks/base/core/api/current.txt:64178,64285`:

- **`RemoteViews.getDrawInstructions()`** (`RemoteViews.java:8575-8593`): Returns
  the `DrawInstructions` held by `SetDrawInstructionAction`, resolving sized
  containers via `findSmallestRemoteView()` and orientation containers via
  `mPortrait`.
- **`RemoteViews.DrawInstructions.getBytes()`** (`RemoteViews.java:10655-10663`):
  Returns an unmodifiable `List<byte[]>` of defensive copies of the raw
  instruction byte payloads.

XR hosts and custom renderers can inspect and feed these payloads directly into
a RemoteCompose player without running standard `View` inflation. Although the
description in `flags.aconfig:131` still mentions a system permission from an
initial prototype, both methods shipped as public APIs with no permission check.

#### RemoteCompose QPR2 inflation, limits, and XR extraction paths

```mermaid
flowchart TD
    RV["RemoteViews (DrawInstructions)"] --> LIM{"enforce_remote_compose_limits<br/>(21 MB cap, no XML mixing)"}
    LIM -->|"Host inflates View"| REP{"replaceable_remote_compose_player<br/>(trunk_staging)"}
    LIM -->|"XR host extracts bytes"| XR["getDrawInstructions().getBytes()<br/>(xr_widgets_support, cp4a)"]
    REP -->|"Disabled"| DIR["Direct new RemoteComposePlayer()"]
    REP -->|"Enabled"| INF["Inflate R.layout.remote_compose_player<br/>via LayoutInflater"]
    INF -->|"Default Factory"| RCP["RemoteComposePlayer"]
    INF -->|"CarRemoteComposeApplier<br/>(Factory2)"| CAR["CarRemoteComposePlayer<br/>+ OemTokenSupport + CarPropertySupport"]
    XR --> EXT["Custom / XR RemoteCompose Renderer"]
```

### 44.12.5 RemoteCompose Loom Pattern and Macro Expansion

RemoteCompose adds the **Loom** macro expansion engine under
`frameworks/base/core/java/com/android/internal/widget/remotecompose/core/operations/loom/`.
`Operations.java` (`Operations.java:336-340,522-526`) registers five v7 opcodes for reusable
pattern templates and loops:

- **`MACRO_FOR_EACH` (244)**: `PatternForEach` expands a template body once per item in an
    `ArrayAccess` collection (`PatternForEach.java:31-112`).
- **`MACRO_DEFINE` (246)**: `PatternDefine` defines a parameterized pattern template with
    an ID, parameter IDs, and body (`PatternDefine.java:31-180`).
- **`MACRO_CALL` (247)**: `PatternInflation` invokes a named or ID-referenced macro with
    argument IDs (`PatternInflation.java:33-212`).
- **`MACRO_ARGUMENT` (248)**: `PatternArgument` inserts the matching operation-block argument
    during expansion (`PatternArgument.java:29-50`).
- **`MACRO_BLOCK` (249)**: `PatternBlock` wraps an operation-block argument passed inside a
    `MACRO_CALL` (`PatternBlock.java:30-46`).

`CoreDocument` owns `mLoomManager` (`CoreDocument.java:1209`). After `nestContainers()`
runs in `initFromBuffer()`, `CoreDocument` calls `expandMacros(mOperations)`
(`CoreDocument.java:1232-1237,1334`). That method initializes `mRemoteComposeState`,
collects data collections via `collectCollections()`, runs `mLoomManager.expandAll()`, and
re-nests the expanded operations.

`LoomManager` (`LoomManager.java:32-124`) indexes `PatternDefine` definitions by integer ID
and by string name. Callers can pre-load macro buffers with `addMacroFromBuffer()`
(`LoomManager.java:66-75`) and enable fallback error handling with `setSafeMode(true)`
(`LoomManager.java:78-80`). During expansion, `resolve()` (`LoomManager.java:114-123`)
looks up each `PatternInflation` target by ID or by document text name.

When `PatternDefine.materialize()` runs (`PatternDefine.java:138-155`), it captures raw
template bytes via `LoomManager.getMacroBuffer()`. It then registers the definition on
`LoomManager`, notifies `document.onMacroFound()`, and omits itself from the output list.
When `PatternInflation.materialize()` runs (`PatternInflation.java:58-111`), it resolves
the definition and forks `RemapContext` with `withInsideMacro(true)`. It binds each
parameter ID to the call's argument ID, records `PatternBlock` arguments, inflates the
body, and expands nested macros recursively.

`ExpansionContext` (`ExpansionContext.java:32-225`) tracks the document, `RemapContext`,
parameter blocks, safe-mode flag, and expansion depth. Its `expandRecursive()` loop caps
nesting at `MAX_EXPANSION_DEPTH` (`64`), throwing a `RuntimeException` or emitting a
`DebugMessage` in safe mode (`ExpansionContext.java:119-157`). `inflateBody()`
(`ExpansionContext.java:212-224`) inflates raw template bytes through a temporary
`RemoteComposeBuffer` using the forked `RemapContext` and nests its containers.

To prevent ID collisions across repeated macro calls, `RemoteComposeBuffer.inflateFromBuffer()`
wraps its `WireBuffer` via `ctx.wrap(mBuffer)` (`RemoteComposeBuffer.java:1033-1077`).
Outside macro expansion, `RemapContext.identity()` returns the raw buffer unchanged
(`RemapContext.java:66-91`). Inside macro expansion, `LoomWireBuffer`
(`LoomWireBuffer.java:26-58`) delegates `declareId()`, `readId()`, `readNanId()`, and
`readLongNanId()` to `RemapContext`.

`RemapContext` (`RemapContext.java:55-263`) shares its ID map with copy-on-write via
`fork()` and enforces a three-tier remapping policy (`RemapContext.java:221-256`):

- **Tier 1 (System Globals, `0..41`)**: `Utils.isSystemGlobal()` IDs keep fixed document
    meanings and are never remapped.
- **Tier 2 (Macro-Local IDs, `0x4000..0x4FFF`)**: `Utils.isMacroLocal()` IDs receive a
    fresh ID from `CoreDocument.getNextId()` unless already bound.
- **Regular IDs**: When `mIsInsideMacro` is true, non-global ID declarations also allocate
    fresh IDs so macro internals do not collide.

---

## 44.13 Try It: Build a Custom Widget

This section gives a practical exercise that shows the concepts covered
in this chapter.

### 44.13.1 XML-Based Widget (Traditional)

**Step 1: Create the AppWidgetProvider**

```java
// src/com/example/widget/MyWidgetProvider.java
public class MyWidgetProvider extends AppWidgetProvider {

    @Override
    public void onUpdate(Context context, AppWidgetManager appWidgetManager,
            int[] appWidgetIds) {
        for (int appWidgetId : appWidgetIds) {
            RemoteViews views = new RemoteViews(
                    context.getPackageName(), R.layout.widget_layout);

            // Set text
            views.setTextViewText(R.id.widget_title, "My Widget");
            views.setTextViewText(R.id.widget_subtitle,
                    new SimpleDateFormat("HH:mm").format(new Date()));

            // Set click handler
            Intent intent = new Intent(context, MainActivity.class);
            PendingIntent pendingIntent = PendingIntent.getActivity(
                    context, 0, intent, PendingIntent.FLAG_IMMUTABLE);
            views.setOnClickPendingIntent(R.id.widget_root, pendingIntent);

            appWidgetManager.updateAppWidget(appWidgetId, views);
        }
    }

    @Override
    public void onEnabled(Context context) {
        // First widget instance placed -- start any background work
    }

    @Override
    public void onDisabled(Context context) {
        // Last widget instance removed -- clean up
    }
}
```

**Step 2: Define the widget layout**

```xml
<!-- res/layout/widget_layout.xml -->
<LinearLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:id="@+id/widget_root"
    android:layout_width="match_parent"
    android:layout_height="match_parent"
    android:orientation="vertical"
    android:padding="16dp"
    android:background="@drawable/widget_background">

    <TextView
        android:id="@+id/widget_title"
        android:layout_width="wrap_content"
        android:layout_height="wrap_content"
        android:textSize="18sp"
        android:textColor="?android:attr/textColorPrimary" />

    <TextView
        android:id="@+id/widget_subtitle"
        android:layout_width="wrap_content"
        android:layout_height="wrap_content"
        android:textSize="14sp"
        android:textColor="?android:attr/textColorSecondary" />
</LinearLayout>
```

**Step 3: Define widget metadata**

```xml
<!-- res/xml/widget_info.xml -->
<appwidget-provider xmlns:android="http://schemas.android.com/apk/res/android"
    android:minWidth="180dp"
    android:minHeight="60dp"
    android:targetCellWidth="3"
    android:targetCellHeight="1"
    android:updatePeriodMillis="1800000"
    android:initialLayout="@layout/widget_layout"
    android:resizeMode="horizontal|vertical"
    android:widgetCategory="home_screen"
    android:widgetFeatures="reconfigurable|configuration_optional"
    android:previewLayout="@layout/widget_layout"
    android:description="@string/widget_description" />
```

**Step 4: Register in AndroidManifest.xml**

```xml
<receiver android:name=".widget.MyWidgetProvider"
    android:exported="true">
    <intent-filter>
        <action android:name="android.appwidget.action.APPWIDGET_UPDATE" />
    </intent-filter>
    <meta-data
        android:name="android.appwidget.provider"
        android:resource="@xml/widget_info" />
</receiver>
```

### 44.13.2 Collection Widget with RemoteViewsService

**Step 1: Implement the factory**

```java
// src/com/example/widget/MyRemoteViewsFactory.java
public class MyWidgetService extends RemoteViewsService {
    @Override
    public RemoteViewsFactory onGetViewFactory(Intent intent) {
        return new MyRemoteViewsFactory(this, intent);
    }
}

class MyRemoteViewsFactory implements RemoteViewsService.RemoteViewsFactory {
    private List<String> mItems = new ArrayList<>();

    @Override
    public void onDataSetChanged() {
        // Fetch fresh data -- this runs on a binder thread,
        // heavy work is safe here
        mItems.clear();
        mItems.addAll(fetchItems());
    }

    @Override
    public RemoteViews getViewAt(int position) {
        RemoteViews rv = new RemoteViews(mPackageName,
                R.layout.widget_list_item);
        rv.setTextViewText(R.id.item_text, mItems.get(position));

        // Fill-in intent for individual item clicks
        Intent fillInIntent = new Intent();
        fillInIntent.putExtra("item_position", position);
        rv.setOnClickFillInIntent(R.id.item_root, fillInIntent);

        return rv;
    }

    @Override
    public int getCount() { return mItems.size(); }

    @Override
    public RemoteViews getLoadingView() { return null; } // Use default

    @Override
    public int getViewTypeCount() { return 1; }

    @Override
    public long getItemId(int position) { return position; }

    @Override
    public boolean hasStableIds() { return true; }

    @Override
    public void onCreate() { }

    @Override
    public void onDestroy() { mItems.clear(); }
}
```

**Step 2: Set up the adapter in the provider**

```java
@Override
public void onUpdate(Context context, AppWidgetManager manager,
        int[] appWidgetIds) {
    for (int id : appWidgetIds) {
        RemoteViews views = new RemoteViews(context.getPackageName(),
                R.layout.widget_collection);

        // Set up the collection adapter
        Intent serviceIntent = new Intent(context, MyWidgetService.class);
        views.setRemoteAdapter(R.id.widget_list, serviceIntent);
        views.setEmptyView(R.id.widget_list, R.id.widget_empty);

        // Set up click template
        Intent clickIntent = new Intent(context, DetailActivity.class);
        PendingIntent clickPending = PendingIntent.getActivity(
                context, 0, clickIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_MUTABLE);
        views.setPendingIntentTemplate(R.id.widget_list, clickPending);

        manager.updateAppWidget(id, views);
    }
}
```

### 44.13.3 Sized RemoteViews for Responsive Layout

```java
@Override
public void onUpdate(Context context, AppWidgetManager manager,
        int[] appWidgetIds) {
    for (int id : appWidgetIds) {
        Map<SizeF, RemoteViews> viewMapping = new ArrayMap<>();

        // Small: 2x1 cells -- show only title
        RemoteViews small = new RemoteViews(context.getPackageName(),
                R.layout.widget_small);
        small.setTextViewText(R.id.title, "Title");
        viewMapping.put(new SizeF(120f, 40f), small);

        // Medium: 3x2 cells -- show title and image
        RemoteViews medium = new RemoteViews(context.getPackageName(),
                R.layout.widget_medium);
        medium.setTextViewText(R.id.title, "Title");
        medium.setImageViewResource(R.id.image, R.drawable.preview);
        viewMapping.put(new SizeF(200f, 100f), medium);

        // Large: 4x3 cells -- show title, image, and description
        RemoteViews large = new RemoteViews(context.getPackageName(),
                R.layout.widget_large);
        large.setTextViewText(R.id.title, "Title");
        large.setImageViewResource(R.id.image, R.drawable.preview);
        large.setTextViewText(R.id.description, "Full description");
        viewMapping.put(new SizeF(300f, 200f), large);

        manager.updateAppWidget(id, new RemoteViews(viewMapping));
    }
}
```

### 44.13.4 RemoteCompose Widget (DrawInstructions)

```java
@Override
public void onUpdate(Context context, AppWidgetManager manager,
        int[] appWidgetIds) {
    for (int id : appWidgetIds) {
        // Build a RemoteCompose document
        RemoteComposeBuffer buffer = new RemoteComposeBuffer();
        // ... add Header, theme, draw operations to buffer ...

        WireBuffer wireBuffer = buffer.getBuffer();
        byte[] documentBytes = Arrays.copyOf(
                wireBuffer.getBuffer(), wireBuffer.getSize());
        List<byte[]> instructions = new ArrayList<>();
        instructions.add(documentBytes);

        DrawInstructions drawInstructions =
                new DrawInstructions.Builder(instructions).build();

        // Create RemoteViews from DrawInstructions
        RemoteViews views = new RemoteViews(drawInstructions);

        manager.updateAppWidget(id, views);
    }
}
```

When the host applies these RemoteViews, `RemoteViews.inflateViewInternal()`
checks `hasDrawInstructions()`. It then creates a `RemoteComposePlayer`
directly, or inflates `R.layout.remote_compose_player` through `LayoutInflater`
when `replaceable_remote_compose_player` is enabled.

### 44.13.5 Engagement Metrics

```java
// In your widget's AppWidgetHostView setup
RemoteViews views = new RemoteViews(packageName, R.layout.widget);

// Tag views for event tracking
views.setAppWidgetEventTag(R.id.button_1, 1001);
views.setAppWidgetEventTag(R.id.scroll_list, 2001);

// Later, query the calling package's events over a time window
List<AppWidgetEvent> events =
        AppWidgetManager.getInstance(context)
                .queryAppWidgetEvents(beginTimeMillis, endTimeMillis);
for (AppWidgetEvent event : events) {
    Duration visible = event.getVisibleDuration();
    int[] clicked = event.getClickedIds();
    int[] scrolled = event.getScrolledIds();
    // Analyze engagement...
}
```

### 44.13.6 Build and Test

To build a widget in the AOSP tree:

```bash
# Build the widget app
m MyWidgetApp

# Install on device
adb install -r $OUT/system/app/MyWidgetApp/MyWidgetApp.apk

# Force a widget update (useful for testing)
adb shell am broadcast -a android.appwidget.action.APPWIDGET_UPDATE \
    --ei appWidgetIds 42 \
    -n com.example.widget/.MyWidgetProvider

# Dump widget service state
adb shell dumpsys appwidget

# Check widget memory usage
adb shell dumpsys meminfo com.example.widget
```

### 44.13.7 Debugging Tips

1. **Widget not appearing in picker**: Verify the `<receiver>` has the correct
    intent-filter and `<meta-data>` in the manifest. Check `adb shell dumpsys
    appwidget` for registered providers.

2. **Updates not arriving**: Check `updatePeriodMillis` (minimum 30 minutes in
    production). Use `AlarmManager` or `WorkManager` for more frequent updates.

3. **RemoteViews crash**: The `ActionException` message typically includes the
    method name and parameter type that failed. Common causes:

    - Using a non-`@RemoteView` view class
    - Nesting depth exceeding `MAX_NESTED_VIEWS` (10)
    - Bitmap size exceeding `mMaxWidgetBitmapMemory`
    - Exceeding the 21 MB `DrawInstructions` cap or mixing XML and `DrawInstructions`

4. **RemoteCompose not rendering**: Verify `RemoteViews.inflateViewInternal()` is
    instantiating or inflating `RemoteComposePlayer` when `hasDrawInstructions()`
    is true. Check document version compatibility with `canBeDisplayed()`.

5. **Engagement metrics not collecting**: Verify the `FLAG_ENGAGEMENT_METRICS`
    feature flag is enabled. Check that `setAppWidgetEventTag()` is called
    before the views are applied.

---

## Summary

The Android widget system is a multi-layer architecture connecting app providers to
host processes through a system service broker:

#### End-to-end widget and RemoteCompose architecture

```mermaid
flowchart TB
    subgraph "Provider App Process"
        P1[AppWidgetProvider]
        P2[RemoteViews Builder]
        P3["RemoteCompose Buffer (new)"]
    end

    subgraph "system_server"
        S1[AppWidgetServiceImpl]
        S2["Widget / Host / Provider models"]
        S3["State persistence (XML)"]
        S4["Engagement metrics pipeline"]
    end

    subgraph "Host App Process (Launcher)"
        H1[AppWidgetHost]
        H2[AppWidgetHostView]
        H3["RemoteViews.apply() / reapply()"]
        H4["RemoteComposePlayer (new)"]
    end

    P1 -->|"Broadcast"| S1
    P2 -->|"updateAppWidget()"| S1
    P3 -->|"DrawInstructions"| P2
    S1 -->|"IAppWidgetHost callback"| H1
    H1 -->|"Handler dispatch"| H2
    H2 -->|"XML layout path"| H3
    H2 -->|"DrawInstructions path"| H4
```

The key takeaways:

1. **RemoteViews** serializes view mutations as typed `Action` objects applied
    to an inflated XML layout. It now unifies `Bitmap` and `Icon` handling via
    `ImageCache` and `ImageReflectionAction`, and serves personal-context
    visualizations via `InsightVisualizerSession`.

2. **AppWidgetService** brokers the relationship between providers and hosts. It
    enforces security policy, the 21 MB `DrawInstructions` cap, bitmap memory
    budgets, state persistence, and `AlarmManager` periodic updates.

3. **RemoteCompose** (343 Java files, `CoreDocument` 1.5.0 / API level 11)
    provides a binary bytecode format for rendering. It supports draw
    operations, layout containers, modifiers, variables, expressions, animations,
    haptics, and accessibility.

4. **The bridge** between XML and RemoteCompose is `DrawInstructions` and
    `SET_DRAW_INSTRUCTION_TAG` (35). Android 17 QPR2 adds strict non-mixing
    guards, public XR byte-extraction getters (`xr_widgets_support`), and
    `LayoutInflater`-based player replacement (`CarRemoteComposePlayer`).

5. **Launcher3** migrates `LauncherWidgetHolder.kt` and
    `LauncherAppWidgetHostView.kt` to Kotlin. It adds background-thread host
    operations, update deferral during animations, auto-advance, and a widget
    picker UI.

### Key Source Paths

| Path | Description |
|---|---|
| `frameworks/base/core/java/android/appwidget/AppWidgetProvider.java` | AppWidget provider base class |
| `frameworks/base/core/java/android/appwidget/AppWidgetHost.java` | AppWidget host abstraction |
| `frameworks/base/core/java/android/appwidget/AppWidgetEvent.java` | Widget event model |
| `frameworks/base/core/java/android/appwidget/AppWidgetHostView.java` | Host view that renders widgets |
| `frameworks/base/core/java/android/appwidget/AppWidgetManager.java` | Public API entry point |
| `frameworks/base/core/java/android/appwidget/AppWidgetProviderInfo.java` | Widget metadata |
| `frameworks/base/services/appwidget/java/com/android/server/appwidget/AppWidgetServiceImpl.java` | system_server implementation |
| `frameworks/base/core/java/android/widget/RemoteViews.java` | RemoteViews serialization, `ImageCache`, and XR getters |
| `frameworks/base/core/java/android/widget/RemoteViewsSerializers.java` | RemoteViews protobuf preview serialization |
| `frameworks/base/core/proto/android/widget/remoteviews.proto` | `RemoteViewsProto` preview wire format |
| `frameworks/base/core/res/res/layout/remote_compose_player.xml` | Replaceable `RemoteComposePlayer` layout |
| `frameworks/base/core/java/android/widget/RemoteViewsService.java` | Collection widget service |
| `frameworks/base/core/java/android/widget/RemoteViewsAdapter.java` | Collection widget adapter |
| `frameworks/base/core/java/android/service/personalcontext/embedded/InsightVisualizerSession.java` | Personal context `RemoteViews` visualizer session |
| `frameworks/base/core/java/android/service/personalcontext/embedded/VisualizerViewAction.java` | Personal context interactive view actions |
| `frameworks/base/packages/SystemUI/src/com/android/systemui/personalcontext/VisualizerViewHostService.kt` | SystemUI `SurfaceControlViewHost` for visualizer `RemoteViews` |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/core/CoreDocument.java` | RemoteCompose document model |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/core/Operations.java` | RemoteCompose operations registry |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/core/WireBuffer.java` | RemoteCompose wire format |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/core/operations/loom/LoomManager.java` | Loom pattern registry and expansion entry point |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/core/operations/loom/PatternDefine.java` | Loom `MACRO_DEFINE` pattern template operation |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/core/operations/loom/PatternInflation.java` | Loom `MACRO_CALL` pattern invocation and inflation |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/core/operations/loom/ExpansionContext.java` | Recursive macro materialization and depth guard |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/core/operations/loom/RemapContext.java` | Three-tier ID remapping and copy-on-write scoping |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/core/operations/loom/LoomWireBuffer.java` | Remapping `WireBuffer` wrapper for Loom inflation |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/core/PaintContext.java` | RemoteCompose paint context |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/player/RemoteComposePlayer.java` | RemoteCompose player |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/player/RemoteDocument.java` | RemoteCompose document loader |
| `frameworks/base/core/java/com/android/internal/widget/remotecompose/player/platform/AndroidPaintContext.java` | Android-specific paint context |
| `frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/NotifRemoteViewsFactory.kt` | Notification RemoteViews factory |
| `packages/apps/Launcher3/src/com/android/launcher3/widget/LauncherWidgetHolder.kt` | Launcher3 widget host holder |
| `packages/apps/Launcher3/src/com/android/launcher3/widget/LauncherAppWidgetHostView.kt` | Launcher3 host view |
| `packages/services/Car/car-builtin-lib/src/android/car/builtin/remotecompose/CarRemoteComposePlayer.java` | AAOS RemoteCompose player subclass |
| `packages/services/Car/car-lib/src/android/car/widget/remotecompose/CarRemoteComposeApplier.java` | AAOS `Factory2` context wrapper for player replacement |
