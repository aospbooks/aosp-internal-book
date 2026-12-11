# Chapter 49: Launcher3 - The Android Home Screen

Launcher3 is the default home screen application in AOSP, responsible for the experience
users see first after unlocking their device. It manages app icons on the workspace,
the all-apps drawer, widgets, folders, drag-and-drop, and the taskbar on large screens.
Through its Quickstep integration, it also manages the recent-apps overview. The
codebase lives in `packages/apps/Launcher3/`. It has about fifteen top-level
directories of Java and Kotlin source, plus a `quickstep/` module for gesture-navigation
and recents features.

This chapter walks through the full architecture of Launcher3. It starts at the model
layer, which loads workspace data off a background thread. It continues through the view
hierarchy, which renders icons and widgets. It ends at the drag-and-drop engine, which
ties it all together. Every section
references real AOSP source files and quotes key code constructs.

---

## 49.1 Launcher3 Architecture

### 49.1.1 Project Layout

The top-level directory of Launcher3 is organized as follows:

```
packages/apps/Launcher3/
  src/                     # Core launcher source
  quickstep/               # Gesture nav, recents, taskbar
  src_no_quickstep/        # Stubs for builds without quickstep
  src_plugins/             # Plugin interfaces
  shared/                  # Code shared across variants (e.g. TestProtocol)
  res/                     # Resources (layouts, XML configs)
  protos/                  # Protocol buffer definitions
  protos_overrides/        # Per-build proto overrides
  modules/                 # Modular features (widgetpicker, appfunctions, composelib, concurrent)
  aconfig/                 # aconfig feature-flag definitions
  dagger/                  # Dagger dependency injection modules
  go/                      # Android Go variant overrides
  checks/                  # Lint and error-prone checks
  tests/                   # Unit and integration tests
  tools/                   # Build tooling
  AndroidManifest.xml      # Application manifest
  Android.bp               # Soong build file
```

There is no longer a separate `compose/` directory; Compose UI and AppFunctions
modules now live under `modules/` (notably `modules/widgetpicker/` and
`modules/appfunctions/`).

The primary source tree at `src/com/android/launcher3/` contains the following
key subdirectories:

| Subdirectory | Purpose |
|---|---|
| `allapps/` | All-apps drawer, alphabetical list, tabs |
| `dragndrop/` | Drag controller, drag layer, drag views |
| `folder/` | Folder icon, folder paged view, grid organizer |
| `widget/` | Widget host views, widget picker |
| `model/` | Data model, loader task, database |
| `icons/` | Icon cache, icon provider |
| `graphics/` | Theme manager, scrim, shape delegate |
| `statemanager/` | State machine for launcher states |
| `celllayout/` | Cell layout parameters, reorder algorithms |
| `search/` | Search algorithm interfaces |
| `responsive/` | Responsive grid specifications |
| `touch/` | Touch controllers, click handlers |
| `anim/` | Animation utilities |
| `config/` | Feature flags |
| `deviceprofile/` | Device-specific layout profiles |
| `views/` | Common view utilities |
| `popup/` | Long-press popup menus |
| `shortcuts/` | Deep shortcuts |
| `logging/` | Stats and event logging |

### 49.1.2 The Main Activity: Launcher

The entry point is `Launcher.java`, a large class that extends `StatefulActivity<LauncherState>`:

```java
// src/com/android/launcher3/Launcher.java
public class Launcher extends StatefulActivity<LauncherState>
        implements InvariantDeviceProfile.OnIDPChangeListener {
```

`StatefulActivity` is a generic base class that integrates with the `StateManager`
to handle transitions between launcher states (NORMAL, ALL_APPS, SPRING_LOADED,
EDIT_MODE, and others). The `Callbacks` interface defined in `BgDataModel`
provides the contract through which the model layer delivers loaded data to the
UI. `Launcher` does not implement it itself. It owns the implementer,
`ModelCallbacks` (`src/com/android/launcher3/ModelCallbacks.kt`), as its
`modelCallbacks` field.

The key member variables of `Launcher` establish the view hierarchy:

```java
// src/com/android/launcher3/Launcher.java
Workspace<?> mWorkspace;
DragLayer mDragLayer;
Hotseat mHotseat;
ActivityAllAppsContainerView<Launcher> mAppsView;
AllAppsTransitionController mAllAppsController;
ScrimView mScrimView;
LauncherDragController mDragController;
```

### 49.1.3 Launcher Lifecycle: onCreate

The `onCreate` method is the central initialization path. Here is the sequence:

```java
// src/com/android/launcher3/Launcher.java, onCreate()
protected void onCreate(Bundle savedInstanceState) {
    // 1. Startup tracing
    TraceHelper.INSTANCE.beginSection(ON_CREATE_EVT);

    super.onCreate(savedInstanceState);
    mWallpaperThemeManager = new WallpaperThemeManager(this);

    // 2. Obtain the application-wide state
    LauncherAppState app = LauncherAppState.getInstance(this);
    mModel = app.getModel();

    // 3. Initialize device profile and rotation
    mRotationHelper = new RotationHelper(this);
    InvariantDeviceProfile idp = app.getInvariantDeviceProfile();
    initDeviceProfile(idp);

    // 4. Set up drag controller and state manager
    initDragController();
    mAllAppsController = new AllAppsTransitionController(this);
    mStateManager = new StateManager<>(this, NORMAL);

    // 5. Widget infrastructure
    mAppWidgetManager = new WidgetManagerHelper(this);
    mAppWidgetHolder = LauncherWidgetHolder.newInstance(this);

    // 6. Inflate views
    setupViews();

    // 7. Start widget listening
    mAppWidgetHolder.startListening();

    // 8. Start model loading
    if (useModelRepositoryBinding()) {
        mModel.activate();
    } else {
        mModel.addCallbacksAndLoad(modelCallbacks);
    }
    modelCallbacks.bindWorkspaceDataModel();
}
```

Note that `Launcher` registers its `modelCallbacks` field -- not itself -- as the
model callback (or, on the new repository-binding path, simply activates the
model).

#### Launcher Initialization Sequence

```mermaid
sequenceDiagram
    participant System
    participant Launcher
    participant LauncherAppState
    participant LauncherModel
    participant LoaderTask
    participant DB as LauncherProvider

    System->>Launcher: onCreate()
    Launcher->>LauncherAppState: getInstance()
    LauncherAppState-->>Launcher: model, IDP, iconCache
    Launcher->>Launcher: initDeviceProfile()
    Launcher->>Launcher: setupViews()
    Launcher->>LauncherModel: addCallbacksAndLoad()
    LauncherModel->>LoaderTask: run() [MODEL_EXECUTOR]
    LoaderTask->>DB: loadWorkspace()
    LoaderTask->>DB: loadAllApps()
    LoaderTask-->>LauncherModel: data ready
    LauncherModel-->>Launcher: bindWorkspace()
    LauncherModel-->>Launcher: bindAllApps()
    LauncherModel-->>Launcher: bindWidgets()
```

### 49.1.4 LauncherAppState: The Singleton Hub

`LauncherAppState` (now a Kotlin `data class`) aggregates the core singletons:

```kotlin
// src/com/android/launcher3/LauncherAppState.kt
@Deprecated("Inject the specific targets directly instead of using LauncherAppState")
data class LauncherAppState
@Inject
constructor(
    @ApplicationContext val context: Context,
    val iconProvider: LauncherIconProvider,
    val iconCache: IconCache,
    val model: LauncherModel,
    val invariantDeviceProfile: InvariantDeviceProfile,
    @Named("SAFE_MODE") val isSafeModeEnabled: Boolean,
)
```

Note the `@Deprecated` annotation -- the codebase is migrating toward Dagger injection
of individual components rather than going through this singleton. The `companion object`
still exposes the legacy `INSTANCE` and `getInstance()` accessor for compatibility.

### 49.1.5 LauncherModel: The Data Backbone

`LauncherModel` is annotated `@LauncherAppSingleton` and manages all in-memory
launcher data. It is constructed via Dagger injection:

```kotlin
// src/com/android/launcher3/LauncherModel.kt
@LauncherAppSingleton
class LauncherModel
@Inject
constructor(
    @ApplicationContext private val context: Context,
    private val taskControllerProvider: Provider<ModelTaskController>,
    private val iconCache: IconCache,
    private val installQueue: ItemInstallQueue,
    @Named("ICONS_DB") dbFileName: String?,
    initializer: ModelInitializer,
    lifecycle: DaggerSingletonTracker,
    val modelDelegate: ModelDelegate,
    private val mBgAllAppsList: AllAppsList,
    private val mBgDataModel: BgDataModel,
    private val loaderFactory: LoaderTaskFactory,
    private val binderFactory: BaseLauncherBinderFactory,
    val modelDbController: ModelDbController,
    private val modelWriterFactory: ModelWriterFactory,
    dumpManager: DumpManager,
) : LauncherDumpable {
```

The model maintains two critical data structures:

- **`BgDataModel`** -- holds workspace items, folders, app widgets, and screen order
- **`AllAppsList`** -- holds the complete list of launchable activities

Loading runs on `MODEL_EXECUTOR` (a dedicated background thread). The model tracks load
state with `mModelLoaded`, `mLoaderTask`, and `lastLoadId`:

```kotlin
// src/com/android/launcher3/LauncherModel.kt
fun isModelLoaded() =
    synchronized(mLock) { mModelLoaded && mLoaderTask == null && !mModelDestroyed }
```

### 49.1.6 Model-View Separation

The architecture follows a strict model-view separation:

```mermaid
graph TD
    subgraph "Background Thread (MODEL_EXECUTOR)"
        LT[LoaderTask]
        BDM[BgDataModel]
        AAL[AllAppsList]
        DB[LauncherProvider / SQLite]
    end

    subgraph "Main Thread"
        L[Launcher Activity]
        WS[Workspace]
        HA[Hotseat]
        AA[AllAppsContainerView]
        WP[WidgetPicker]
    end

    LT -->|reads| DB
    LT -->|populates| BDM
    LT -->|populates| AAL
    BDM -->|bindWorkspace| L
    AAL -->|bindAllApps| L
    L -->|displays| WS
    L -->|displays| HA
    L -->|displays| AA
    L -->|displays| WP
```

`ModelCallbacks` (`src/com/android/launcher3/ModelCallbacks.kt`) implements the
`Callbacks` interface. `Launcher` owns this implementer as its `modelCallbacks` field.
The implementer forwards bound data into the launcher view hierarchy. The interface
defines the binding contract:

- `bindCompleteModel()` -- delivers the full workspace model in one rebind
- `bindItemsAdded()` / `bindItemsUpdated()` -- deliver workspace item deltas
- `bindAllApplications()` -- delivers the full app list
- `bindAllWidgets()` -- delivers the widget catalog for the picker

Model writes go through `ModelWriter`, obtained via `LauncherModel.getWriter()`.
All database mutations happen on the model thread, ensuring consistency.

When `bind_model_using_repository` (`aconfig/launcher.aconfig:473-477`, enabled in
`cp3a`) is active, `LauncherModel.useModelRepositoryBinding()`
(`src/com/android/launcher3/LauncherModel.kt:398-400`) switches binding to a
reactive repository model. `Launcher` calls `mModel.activate()` instead of
`addCallbacksAndLoad()`, and `ModelCallbacks.bindWorkspaceDataModel()`
(`src/com/android/launcher3/Launcher.java:483-488`,
`src/com/android/launcher3/ModelCallbacks.kt:78-112`) subscribes to
`HomeScreenRepository.workspaceState`
(`src/com/android/launcher3/model/repository/HomeScreenRepository.kt:37-57`) for
`AddEvent`, `RemoveEvent`, `UpdateEvent`, and `FullRefresh` updates.

Backup and restore state across model loading and widget rebinding lives in
`RestoreStateManager`
(`src/com/android/launcher3/provider/RestoreStateManager.kt:29-102`), active in
`cp4a` restore workflows. It tracks `RESTORE_DEVICE`, `IS_RESTORE_DEFERRED`, and
pending `APP_WIDGET_IDS` mappings for `LauncherBackupAgent.java:72`,
`RestoreDbTask.kt:64`, and `RestoreAppWidgetIdsImpl.kt:40`.

### 49.1.7 State Machine

`StateManager` is a generic state machine that drives animated transitions between
launcher states. Each state is a subclass of `LauncherState`:

```java
// src/com/android/launcher3/LauncherState.java
public abstract class LauncherState implements BaseState<LauncherState> {
    public static final int HOTSEAT_ICONS = 1 << 0;
    public static final int ALL_APPS_CONTENT = 1 << 1;
    public static final int WORKSPACE_PAGE_INDICATOR = 1 << 5;
    public static final int FLOATING_SEARCH_BAR = 1 << 7;
    // ...
    public static final int FLAG_MULTI_PAGE = BaseState.getFlag(0);
    public static final int FLAG_WORKSPACE_ICONS_CAN_BE_DRAGGED = BaseState.getFlag(2);
    public static final int FLAG_RECENTS_VIEW_VISIBLE = BaseState.getFlag(6);
```

Each state carries an `ordinal` field, set from the matching `*_STATE_ORDINAL`
constant in `TestProtocol` (`shared/src/com/android/launcher3/testing/shared/TestProtocol.java`)
that the state's definition in `LauncherState.java` passes to its constructor. The
values are not a contiguous "UI layer" order; they are the stable identifiers shared
with the test harness:

| State | Ordinal | Description |
|---|---|---|
| `NORMAL` | 0 | Default workspace view |
| `SPRING_LOADED` | 1 | Workspace shrunk during drag |
| `OVERVIEW` | 2 | Recents view (Quickstep) |
| `OVERVIEW_MODAL_TASK` | 3 | Task menu open |
| `QUICK_SWITCH` | 4 | Quick switch gesture |
| `ALL_APPS` | 5 | All-apps drawer open |
| `BACKGROUND_APP` | 6 | App is in foreground |
| `HINT_STATE` | 7 | Swipe-up hint indicator |
| `HINT_STATE_TWO_BUTTON` | 8 | Two-button-nav hint indicator |
| `OVERVIEW_SPLIT_SELECT` | 9 | Split-screen selection |
| `EDIT_MODE` | 10 | Workspace customization mode |
| `DESKTOP_DRAG_MODE` | 11 | Drag into a desktop window |

The `StateManager` drives transitions with animations:

```java
// src/com/android/launcher3/statemanager/StateManager.java
public class StateManager<S extends BaseState<S>, T extends StatefulContainer<S>> {
    private final AnimationState<S> mConfig = new AnimationState<>();
    private final T mContainer;
    private final ArrayList<StateListener<S>> mListeners = new ArrayList<>();
    private S mState;
    private S mLastStableState;
    private S mCurrentStableState;
```

State handlers (`StateHandler<S>[]`) are responsible for applying state-specific
property changes. For example, `AllAppsTransitionController` adjusts the vertical
position and alpha of the all-apps panel during transitions.

The `packages/apps/Launcher3/protolog/` module wraps `ProtoLog` tracing behind
static proxy classes registered under `QuickstepProtoLogGroup`
(`protolog/src/com/android/quickstep/util/QuickstepProtoLogGroup.java:29-36`).
`StateManagerProtoLogProxy`
(`protolog/src/com/android/launcher3/util/StateManagerProtoLogProxy.java:33-36`)
records state-manager transitions when `enable_state_manager_proto_log` (`cp3a`
enabled) is active. `RecentsSurfaceProtoLogProxy`
(`protolog/src/com/android/quickstep/util/RecentsSurfaceProtoLogProxy.java:42-46`)
traces surface-hosted overview events under `enable_recents_window_proto_log`
(`cp3a` enabled). `OverviewCommandHelperProtoLogProxy`
(`protolog/src/com/android/launcher3/util/OverviewCommandHelperProtoLogProxy.java:32`)
logs command-queue execution.

### 49.1.8 Dependency Injection with Dagger

The Launcher3 codebase uses Dagger for dependency injection, with key annotations:

- `@LauncherAppSingleton` -- scoped to the application lifecycle
- `@ApplicationContext` -- the application `Context`
- `@Inject` -- constructor injection
- `@Named` -- qualifier for specific instances (e.g., `"ICONS_DB"`)

The DI graph is rooted at `LauncherAppComponent`, which provides singletons like
`InvariantDeviceProfile`, `LauncherModel`, `IconCache`, and `ThemeManager`.

```mermaid
graph TD
    LAC[LauncherAppComponent] --> IDP[InvariantDeviceProfile]
    LAC --> LM[LauncherModel]
    LAC --> IC[IconCache]
    LAC --> TM[ThemeManager]
    LAC --> LP[LauncherPrefs]
    LM --> MTC[ModelTaskController]
    LM --> BDM[BgDataModel]
    LM --> AAL[AllAppsList]
    LM --> MDC[ModelDbController]
```

---

## 49.2 App Icons and Grid

### 49.2.1 ItemInfo Hierarchy

Every element on the launcher home screen -- app icons, shortcuts, widgets, folders --
is represented by a subclass of `ItemInfo`:

```java
// src/com/android/launcher3/model/data/ItemInfo.java
public class ItemInfo {
    public int id = NO_ID;
    public int itemType;
    public int container = NO_ID;
    public int screenId = -1;
    public int cellX = -1;
    public int cellY = -1;
    public int spanX = 1;
    public int spanY = 1;
    public int rank = 0;
    public CharSequence title;
```

The `itemType` field determines the concrete type:

| Constant | Value | Meaning |
|---|---|---|
| `ITEM_TYPE_APPLICATION` | 0 | App shortcut |
| `ITEM_TYPE_FOLDER` | 2 | Folder container |
| `ITEM_TYPE_APPWIDGET` | 4 | App widget |
| `ITEM_TYPE_DEEP_SHORTCUT` | 6 | Pinned deep shortcut |
| `ITEM_TYPE_TASK` | 7 | Task (recents) |
| `ITEM_TYPE_QSB` | 8 | Quick search bar slot |
| `ITEM_TYPE_APP_GROUP` | 10 | App pair for split screen (its `toString` label is still `"APP_PAIR"`) |
| `ITEM_TYPE_FILE_SYSTEM_FILE` | 12 | Home screen file |
| `ITEM_TYPE_FILE_SYSTEM_FOLDER` | 13 | Home screen folder |

The inheritance tree:

```mermaid
classDiagram
    class ItemInfo {
        +int id
        +int itemType
        +int container
        +int screenId
        +int cellX, cellY
        +int spanX, spanY
        +CharSequence title
    }

    class ItemInfoWithIcon {
        +BitmapInfo bitmap
        +int runtimeStatusFlags
    }

    class WorkspaceItemInfo {
        +Intent intent
        +int status
        +ShortcutInfo shortcutInfo
    }

    class AppInfo {
        +ComponentName componentName
        +Intent intent
    }

    class CollectionInfo {
        +add(ItemInfo)* void
        +getContents()* List~ItemInfo~
        +getAppContents()* List~WorkspaceItemInfo~
    }

    class FolderInfo {
        -ArrayList~ItemInfo~ contents
        +FolderNameInfos suggestedFolderNames
    }

    class LauncherAppWidgetInfo {
        +int appWidgetId
        +ComponentName providerName
    }

    class AppPairInfo {
        -List~WorkspaceItemInfo~ contents
    }

    class PackageItemInfo {
        +String packageName
    }

    ItemInfo <|-- ItemInfoWithIcon
    ItemInfoWithIcon <|-- WorkspaceItemInfo
    ItemInfoWithIcon <|-- AppInfo
    ItemInfo <|-- CollectionInfo
    CollectionInfo <|-- FolderInfo
    ItemInfo <|-- LauncherAppWidgetInfo
    CollectionInfo <|-- AppPairInfo
    ItemInfoWithIcon <|-- PackageItemInfo
```

The `container` field specifies where the item lives:

```java
// src/com/android/launcher3/LauncherSettings.java
public static final int CONTAINER_DESKTOP = -100;
public static final int CONTAINER_HOTSEAT = -101;
public static final int CONTAINER_ALL_APPS = -104;
```

### 49.2.2 CellLayout: The Grid Container

`CellLayout` is the fundamental grid container. Every workspace page and the hotseat
are `CellLayout` instances. It manages a grid of cells where items can be placed:

```java
// src/com/android/launcher3/CellLayout.java
public class CellLayout extends ViewGroup {
    @Thunk int mCellWidth;
    @Thunk int mCellHeight;
    protected Point mBorderSpace;
    protected int mCountX;
    protected int mCountY;
```

Each `CellLayout` maintains a `GridOccupancy` that tracks which cells are occupied:

```java
// src/com/android/launcher3/util/GridOccupancy.java
public class GridOccupancy {
    private final int mCountX;
    private final int mCountY;
    public final boolean[][] cells;
```

Items are positioned using `CellLayoutLayoutParams`:

```java
// src/com/android/launcher3/celllayout/CellLayoutLayoutParams.java
public class CellLayoutLayoutParams extends MarginLayoutParams {
    private int mCellX;
    private int mCellY;
    private int mTmpCellX;
    private int mTmpCellY;
    public boolean useTmpCoords;
    public int cellHSpan;
    public int cellVSpan;
```

The cell coordinates are private and reached through getter/setter accessors;
only the span fields are public.

The `CellLayout` uses a child container called `ShortcutAndWidgetContainer` that
performs the actual layout of children. This separation allows `CellLayout` to
manage the grid logic while the container handles `ViewGroup` layout mechanics.

### 49.2.3 Workspace: The Paging Container

`Workspace` extends `PagedView` and holds multiple `CellLayout` pages:

```java
// src/com/android/launcher3/Workspace.java
public class Workspace<T extends View & PageIndicator> extends PagedView<T>
        implements DropTarget, DragSource, View.OnTouchListener,
        LauncherOverlayCallbacks, Insettable {
```

The workspace supports:

- **Horizontal paging** between home screen pages
- **Drag-and-drop** of items between pages
- **Page creation and deletion** based on content
- **Wallpaper scrolling** via `WallpaperOffsetInterpolator`
- **Spring-loaded mode** where pages shrink during drag operations

### 49.2.4 BubbleTextView: The Icon View

`BubbleTextView` is the custom `TextView` subclass that renders app icons:

```java
// src/com/android/launcher3/BubbleTextView.java
public class BubbleTextView extends TextView
        implements ItemInfoUpdateReceiver, DraggableView, Poppable {
```

It renders both the icon (as a compound drawable on top) and the label text below.
Key features include:

- **Notification dots** -- rendered via `DotRenderer` when the app has notifications
- **Download progress** -- overlay progress ring during installation
- **Themed icons** -- monochrome icon rendering when Material You theming is active
- **Running app state** -- visual indicator on taskbar icons for running apps

The view supports multiple display contexts via constants:

```java
// src/com/android/launcher3/BubbleTextView.java
public static final int DISPLAY_WORKSPACE = 0;
public static final int DISPLAY_ALL_APPS = 1;
public static final int DISPLAY_FOLDER = 2;
public static final int DISPLAY_TASKBAR = 5;
public static final int DISPLAY_SEARCH_RESULT = 6;
public static final int DISPLAY_SEARCH_RESULT_SMALL = 7;
```

Long-pressing an icon opens a popup container populated by
`QuickstepLauncher.getSupportedShortcuts(...)`
(`quickstep/src/com/android/launcher3/uioverrides/QuickstepLauncher.java:555-586`).
When `android.security.Flags.appLockApis()` and `Flags.enableAppLockShortcut()`
(`aconfig/launcher.aconfig:504-508`, enabled in `cp4a`) are true, it adds
`APP_LOCK`, backed by `AppLockShortcut`
(`src/com/android/launcher3/popup/AppLockShortcut.kt:41-180`).

### 49.2.5 Hotseat: The Bottom Row

The `Hotseat` is a specialized `CellLayout` that represents the persistent bottom row:

```java
// src/com/android/launcher3/Hotseat.java
public class Hotseat extends CellLayout implements Insettable {
```

It differs from workspace `CellLayout` instances in that:

- It uses a single-row grid (`mCountY = 1`)
- Items are not associated with a specific screen ID
- It participates in predictions (suggested apps appear here)

### 49.2.6 DeviceProfile and Grid Configuration

Launcher3 adapts its grid to different screen sizes through a two-tier system:

**InvariantDeviceProfile (IDP)** is the device-independent specification loaded from
`res/xml/device_profiles.xml`:

```xml
<!-- res/xml/device_profiles.xml -->
<grid-option
    launcher:name="4_by_4"
    launcher:numRows="4"
    launcher:numColumns="4"
    launcher:numFolderRows="3"
    launcher:numFolderColumns="4"
    launcher:numHotseatIcons="4"
    launcher:numExtendedHotseatIcons="6"
    launcher:dbFile="launcher_4_by_4.db"
    launcher:defaultLayoutId="@xml/default_workspace_4x4"
    launcher:deviceCategory="phone|multi_display" >
```

The IDP supports multiple grid sizes (`3_by_3`, `4_by_4`, `5_by_5`, `6_by_5`,
`desktop_6_by_5`) plus a `fixed_landscape_mode` profile. Each grid definition includes display
options that specify icon sizes, text sizes, and border spacing for different
screen dimensions.

**DeviceProfile** is the runtime profile computed for the current display
configuration. It is a Kotlin data class (`src/com/android/launcher3/DeviceProfile.kt:48`)
that incorporates responsive specifications:

```kotlin
// src/com/android/launcher3/DeviceProfile.kt
data class DeviceProfile(
    @JvmField val inv: InvariantDeviceProfile,
    val displayInfo: LauncherDisplayInfo,
    val deviceProperties: DeviceProperties,
    val viewScaleProvider: ViewScaleProvider,
    val displayOptionSpec: DisplayOptionSpec,
    val isScalableGrid: Boolean,
```

Flags that used to be plain fields, such as the inline-QSB and left/right-split
booleans, are now read from sub-profiles (`hotseatProfile.isQsbInline`,
`sysuiProfile.isLeftRightSplit`).

The device profile delegates layout calculations to sub-profiles:

```mermaid
graph TD
    DP[DeviceProfile] --> WSP[WorkspaceProfile]
    DP --> HSP[HotseatProfile]
    DP --> FP[FolderProfile]
    DP --> AAP[AllAppsProfile]
    DP --> OP[OverviewProfile]
    DP --> TBP[TaskbarProfile]
    DP --> DTP[DropTargetProfile]
    DP --> BSP[BottomSheetProfile]
```

The device type classification determines layout behavior:

```java
// src/com/android/launcher3/InvariantDeviceProfile.java
public static final int TYPE_PHONE = 0;
public static final int TYPE_MULTI_DISPLAY = 1;
public static final int TYPE_TABLET = 2;
public static final int TYPE_DESKTOP = 3;
```

### 49.2.7 Icon Loading and Caching

The `IconCache` is responsible for loading and caching app icons. Icons are loaded
asynchronously on a background thread and cached in a SQLite database
(`app_icons.db` by default).

#### Icon Loading Pipeline

```mermaid
sequenceDiagram
    participant UI as UI Thread
    participant IC as IconCache
    participant PM as PackageManager
    participant DB as Icons DB

    UI->>IC: getTitleAndIcon(info)
    IC->>DB: lookup(componentName, user)
    alt Cache hit
        DB-->>IC: cached BitmapInfo
        IC-->>UI: return cached icon
    else Cache miss
        IC->>PM: getActivityIcon()
        PM-->>IC: raw Drawable
        IC->>IC: normalize + theme icon
        IC->>DB: addOrUpdate(entry)
        IC-->>UI: return new icon
    end
```

The `LauncherIconProvider` handles icon loading with theme support. When themed
icons are enabled, it attempts to load a monochrome icon variant and applies
the user's wallpaper-based color palette.

### 49.2.8 Responsive Grid System

The responsive grid system in `src/com/android/launcher3/responsive/` dynamically
adjusts cell sizes and spacing based on available screen space:

```
responsive/
  ResponsiveSpec.kt              # Core spec definition
  ResponsiveSpecsProvider.kt     # Provider for workspace specs
  ResponsiveCellSpecsProvider.kt # Provider for cell specs
  HotseatSpecsProvider.kt        # Provider for hotseat specs
  SizeSpec.kt                    # Individual size specification
  ResponsiveSpecGroup.kt         # Grouping of specs
  ResponsiveSpecsParser.kt       # XML parser for spec files
```

Responsive specs are defined in XML resource files (e.g., `spec_col_count_3_row.xml`,
`spec_handheld_all_apps_3_row.xml`) and the system selects the appropriate spec
based on available dimensions at runtime.

### 49.2.9 Compose Page Indicator

Android 17 QPR2 adds a Jetpack Compose page indicator behind
`com.android.launcher3.enable_compose_page_indicator` (`aconfig/launcher.aconfig:19-23`).
Both `PagedView` (`PagedView.java:212`) and `Folder` (`Folder.java:381`) call
`HorizontalPagerDotsView.replaceWithComposeIfNeeded(...)` during view setup.

When the flag is enabled, `replaceWithComposeIfNeeded(...)`
(`src/com/android/launcher3/pageindicators/HorizontalPagerDotsView.kt:348-405`)
replaces the legacy view-based `PageIndicator`. It swaps in `HorizontalPagerDotsView`
or `HorizontalPagerDotsWithArrowsView`
(`src/com/android/launcher3/pageindicators/HorizontalPagerDotsWithArrowsView.kt:44-47`),
both subclasses of `AbstractComposeView`.

### 49.2.10 Per-Widget Hardware Layers on Swipe

Normally, `CellLayout.enableHardwareLayer(boolean)` (`CellLayout.java:376-386`)
places the entire `ShortcutAndWidgetContainer` onto a single hardware layer during
workspace swipes. Android 17 QPR2 adds a performance experiment behind
`com.android.launcher3.enable_individual_hw_layers_on_swipe`
(`aconfig/launcher.aconfig:896-900`).

When the flag is enabled, `CellLayout` calls
`ShortcutAndWidgetContainer.setWidgetLayersEnabled(hasLayer)`
(`ShortcutAndWidgetContainer.java:320-322`). `ShortcutAndWidgetContainer` returns
`false` from `hasOverlappingRendering()` (`ShortcutAndWidgetContainer.java:285-287`)
and caches only `LauncherAppWidgetHostView` children on `LAYER_TYPE_HARDWARE`. It
also toggles those per-widget layers in `onSetAlpha(int)` when parent alpha drops
below `0xFF` (`ShortcutAndWidgetContainer.java:290-315`).

---

## 49.3 Widget System

### 49.3.1 Widget Architecture Overview

Launcher3's widget system bridges the Android `AppWidgetManager` framework with the
launcher's own view hierarchy. The key classes form a layered architecture:

```mermaid
graph TD
    subgraph AF["Android Framework"]
        AWH_FW[AppWidgetHost]
        AWHV_FW[AppWidgetHostView]
        AWM[AppWidgetManager]
    end

    subgraph LWL["Launcher3 Widget Layer"]
        LWH[LauncherWidgetHolder] --> WHP[WidgetHostProvider]
        WHP --> LAWH[ListenableAppWidgetHost]
        LAWI[LauncherAppWidgetInfo] -->|data| LAWHV[LauncherAppWidgetHostView]
        WMH[WidgetManagerHelper]
    end

    subgraph WPC["Widget Picker (Compose)"]
        WPA[WidgetPickerActivity] --> WPCW[WidgetPickerComposeWrapper]
        WPCW --> VM["Catalog ViewModels<br/>(modules/widgetpicker)"]
        VM --> WPDP[WidgetPickerDataProvider]
        WPDP --> WPD[WidgetPickerData]
    end

    AWH_FW ~~~ LWH
    AWHV_FW ~~~ LAWI
    AWM ~~~ WMH
    AWH_FW --> LAWH
    AWHV_FW --> LAWHV
    AWM --> WMH
    LAWH ~~~ WPA
```

### 49.3.2 LauncherWidgetHolder

`LauncherWidgetHolder` (`src/com/android/launcher3/widget/LauncherWidgetHolder.kt`)
wraps `ListenableAppWidgetHost` to allow widget operations from background threads:

```kotlin
// src/com/android/launcher3/widget/LauncherWidgetHolder.kt
class LauncherWidgetHolder
@AssistedInject
constructor(
    @Assisted("UI_CONTEXT") private val context: Context,
    hostProvider: WidgetHostProvider,
    private val viewFactory: LauncherAppWidgetHostView.Factory,
) {
    private val widgetHost: ListenableAppWidgetHost = hostProvider.host
    val views = SparseArray<LauncherAppWidgetHostView>()
```

The holder tracks activity lifecycle flags (`FLAG_LISTENING`,
`FLAG_STATE_IS_NORMAL`, `FLAG_ACTIVITY_STARTED`) to decide when to listen for
updates. Widget views only receive remote view updates when `FLAGS_SHOULD_LISTEN`
is satisfied (the activity is in `NORMAL` state and started).

### 49.3.3 ListenableAppWidgetHost and WidgetHostProvider

Android 17 QPR2 removes the legacy `LauncherAppWidgetHost` class and consolidates
host handling into `ListenableAppWidgetHost`
(`src/com/android/launcher3/widget/ListenableAppWidgetHost.kt:45`) and
`WidgetHostProvider` (`src/com/android/launcher3/widget/WidgetHostProvider.kt:29-51`).
`WidgetHostProvider` lazily allocates a process-wide `staticWidgetHost` backed by
a dedicated `widgetHolderExecutor` `LooperContext`.

`LauncherWidgetHolder.createView(...)` (`LauncherWidgetHolder.kt:340-397`)
inflates views via `LauncherAppWidgetHostView.Factory`:

```kotlin
// src/com/android/launcher3/widget/LauncherWidgetHolder.kt
protected open fun createViewInternal(
    appWidgetId: Int,
    appWidget: LauncherAppWidgetProviderInfo,
): LauncherAppWidgetHostView {
    val widgetView = viewFactory.createView(context)
    widgetView.setAppWidget(appWidgetId, appWidget)
    widgetView.updateAppWidget(
        widgetHost.getListenerDelegate(appWidgetId).addUpdateHandler(updateHandler)
    )
    return widgetView
}
```

When an already inflated view is attached to a holder,
`attachViewToHostAndGetAttachedView(...)` calls `recycleExistingView(...)` to
re-attach update handlers and refresh `RemoteViews` without recreating the view.

### 49.3.4 Widget Data: LauncherAppWidgetInfo

Widgets are represented in the model by `LauncherAppWidgetInfo`:

```java
// src/com/android/launcher3/model/data/LauncherAppWidgetInfo.java
public class LauncherAppWidgetInfo extends ItemInfo {
    public int appWidgetId;
    public ComponentName providerName;
    public int restoreStatus;
    public int installProgress;
```

The `restoreStatus` field tracks the restore lifecycle:

- `FLAG_ID_NOT_VALID` -- widget ID needs allocation
- `FLAG_PROVIDER_NOT_READY` -- provider not yet installed
- `FLAG_UI_NOT_READY` -- view not yet inflated
- `RESTORE_COMPLETED` -- fully restored

### 49.3.5 Widget Pinning Flow

When a user adds a widget from the widget picker, the following pinning sequence runs.

#### Widget Pinning Sequence

```mermaid
sequenceDiagram
    participant User
    participant WP as WidgetPreview (Compose)
    participant DIL as WidgetPickerDragItemListener
    participant PDH as PendingItemDragHelper
    participant L as Launcher
    participant LWH as LauncherWidgetHolder
    participant WMH as WidgetManagerHelper
    participant AWM as AppWidgetManager
    participant WS as Workspace

    User->>WP: Opens picker, long-press widget
    WP->>DIL: onWidgetInteraction(WidgetDragInfo)
    DIL->>PDH: startDrag() with PendingAddWidgetInfo
    PDH->>L: beginDrag once launcher resumes
    User->>WS: Drop on workspace
    WS->>L: onDropCompleted()
    L->>AWM: bindAppWidgetIdIfAllowed()
    alt Bind allowed
        AWM-->>L: success
        L->>L: completeAddAppWidget()
    else Needs permission
        AWM-->>L: false
        L->>LWH: startBindFlow()
        LWH-->>User: ACTION_APPWIDGET_BIND permission dialog
    end
    L->>WMH: Configure if needed
    L->>WS: Add LauncherAppWidgetHostView
```

### 49.3.6 Widget Picker: WidgetPickerActivity (Compose)

The widget picker is no longer a `RecyclerView`-backed bottom sheet. The
`WidgetsFullSheet` / `WidgetsListAdapter` / `WidgetCell` trio was removed and
replaced by a standalone, Jetpack Compose activity. The host is
`WidgetPickerActivity`:

```kotlin
// src/com/android/launcher3/widgetpicker/WidgetPickerActivity.kt
open class WidgetPickerActivity :
    BaseActivity(), OnBackPressedDispatcherOwner, OnBackAnimationCallback, LifecycleOwner {
```

`WidgetPickerActivity` inflates a `SimpleDragLayer` to host drags, then hands the
actual content to `WidgetPickerComposeWrapper`. The wrapper is an interface with
implementation `WidgetPickerComposeWrapperImpl`:

```kotlin
// src/com/android/launcher3/widgetpicker/WidgetPickerComposeWrapper.kt
interface WidgetPickerComposeWrapper {
    fun showAllWidgets(activity: BaseActivity, widgetPickerConfig: WidgetPickerConfig)
    fun showWidgetsFor(packageName: String, user: UserHandle, /* ... */)
    fun showWidgetsForPinRequest(/* ... */)
}
```

The implementation adds a `ComposeView`, calls `setContent { }`, builds a
`WidgetPickerComponent` Dagger subgraph, and wires up the repositories that feed
the catalog (`WidgetsRepository`, `WidgetUsersRepository`,
`WidgetAppIconsRepository`). On the Quickstep side,
`QuickstepWidgetPickerActivity`
(`quickstep/src/com/android/launcher3/QuickstepWidgetPickerActivity.kt`) extends
`WidgetPickerActivity` to host the picker on additional surfaces (for example a
lock-screen widget picker). It adds wallpaper blur, zoom, and gesture-blocking on
top of the same Compose content.

The composable catalogs live in the `modules/widgetpicker/` module, each driven by
a ViewModel:

| Surface | Composable | ViewModel |
|---|---|---|
| All widgets (landing + search) | `FullWidgetsCatalog` | `FullWidgetsCatalogViewModel` |
| Single-app widgets | `SingleAppWidgetsCatalog` | `SingleAppWidgetsCatalogViewModel` |
| Pin-widget request | `PinAppWidgetCatalog` | `PinAppWidgetCatalogViewModel` |

The full catalog further splits into a `LandingScreen` (featured widgets, with
single- and two-pane variants for large screens) and a `SearchScreen`. Each has
its own ViewModel under
`modules/widgetpicker/ui/src/com/android/launcher3/widgetpicker/ui/fullcatalog/screens/`.
`modules/widgetpicker/Android.bp` splits the picker into modular targets
(`annotations`, `shared`, `data`, `domain`, `ui_data_types`, `ui_components`,
`event_listeners`, `ui`, and `component`) so pure-Kotlin layers avoid Android
resource packaging.

### 49.3.7 Widget Preview Rendering and Drag-Out

There is no `WidgetCell` view in the picker UI anymore. A widget tile is now the
`WidgetPreview` composable
(`modules/widgetpicker/ui_components/src/com/android/launcher3/widgetpicker/ui/components/WidgetPreview.kt`),
laid out by `WidgetsGrid.kt`. `DatabaseWidgetPreviewLoader`
(`src/com/android/launcher3/widget/DatabaseWidgetPreviewLoader.java`) still
exists, though: it is injected into `WidgetsRepositoryImpl`
(`src/com/android/launcher3/widgetpicker/repository/WidgetsRepositoryImpl.kt`),
which uses it to produce the preview bitmaps the composable renders. The data the grid
renders comes from `WidgetPickerData`, exposed by `WidgetPickerDataProvider`:

```kotlin
// src/com/android/launcher3/widget/picker/model/WidgetPickerDataProvider.kt
// holds a WidgetPickerData, whose allWidgets is a List<WidgetsListBaseEntry>
```

Drag-out still ends in the same model-side machinery as before. In the composable,
a long-press is detected by `detectDragGesturesAfterLongPress`, whose `onDragStart`
reports a `WidgetInteractionInfo.WidgetDragInfo` through the
`WidgetPickerEventListeners` interface
(`modules/widgetpicker/event_listeners/src/com/android/launcher3/widgetpicker/event_listeners/WidgetPickerEventListeners.kt`).
`WidgetPickerComposeWrapperImpl` turns that into a `WidgetPickerDragItemListener`
(`src/com/android/launcher3/widgetpicker/listeners/WidgetPickerDragItemListener.kt`),
a `BaseItemDragListener`. It converts the picked widget into a
`PendingAddWidgetInfo`. Once the launcher resumes, it starts the drag through the
unchanged `PendingItemDragHelper`.

### 49.3.8 Widget Resize

Placed widgets can be resized via `AppWidgetResizeFrame` (now a Kotlin file):

```
src/com/android/launcher3/AppWidgetResizeFrame.kt
```

The resize frame draws handles on the widget edges and updates the cell span
as the user drags. Minimum span constraints (`minSpanX`/`minSpanY`, derived from
`AppWidgetProviderInfo.minResizeWidth/Height`) and maximum span constraints
(`maxSpanX`/`maxSpanY`, derived from
`AppWidgetProviderInfo.maxResizeWidth/maxResizeHeight`) are enforced.

### 49.3.9 Widget Visibility Tracking

`WidgetVisibilityTracker` monitors which widgets are currently visible on screen
and notifies the `AppWidgetHost` accordingly, allowing the system to optimize
resource usage for off-screen widgets:

```java
// src/com/android/launcher3/widget/WidgetVisibilityTracker.kt
// Initialized in Launcher.onCreate():
mWidgetVisibilityTracker = new WidgetVisibilityTracker(
    this, mAppWidgetHolder, mWorkspace, mStateManager);
```

---

## 49.4 Drag and Drop

### 49.4.1 Drag-and-Drop Architecture

The drag-and-drop system is one of the most complex subsystems in Launcher3, involving
multiple coordinating classes:

```mermaid
graph TD
    subgraph "Controllers"
        DC[DragController]
        LDC[LauncherDragController]
        SDC[SystemDragController]
        SLDC[SpringLoadedDragController]
    end

    subgraph "Visual Layer"
        DL[DragLayer]
        DV[DragView]
        LDV[LauncherDragView]
    end

    subgraph "Drop Targets"
        WS[Workspace]
        FL[Folder]
        HS[Hotseat]
        DTB[DropTargetBar]
        DD[DeleteDropTarget]
        SD[SecondaryDropTarget]
    end

    subgraph "Data"
        DO[DragObject]
        DI[DragOptions]
    end

    LDC --> DC
    SDC -.->|system drag| DC
    DC --> DL
    DC --> DV
    DV --> LDV
    DC -->|dispatches to| WS
    DC -->|dispatches to| FL
    DC -->|dispatches to| HS
    DC -->|dispatches to| DTB
    DTB --> DD
    DTB --> SD
    DC --> DO
    DC --> DI
    SLDC -->|timer| WS
```

### 49.4.2 DragController

`DragController` is the concrete base class (extended by
`LauncherDragController`) that manages the drag lifecycle:

```java
// src/com/android/launcher3/dragndrop/DragController.java
public class DragController implements DragDriver.EventListener, TouchController {

    private static final int DEEP_PRESS_DISTANCE_FACTOR = 3;

    private final ActivityContext mActivity;
    protected DragDriver mDragDriver = null;
    public DragOptions mOptions;
    protected final Point mMotionDown = new Point();
    protected final Point mLastTouch = new Point();

    public DropTarget.DragObject mDragObject;

    private final ArrayList<DropTarget> mDropTargets = new ArrayList<>();
    private final ArrayList<DragListener> mListeners = new ArrayList<>();
    protected DropTarget mLastDropTarget;
```

The drag lifecycle:

1. **Pre-drag** -- A long press is detected; the controller enters pre-drag mode
2. **Drag start** -- If the user moves beyond the threshold, `DragView` is created
3. **Drag move** -- Touch events update `DragView` position and find drop targets
4. **Drop** -- The item is released; the appropriate `DropTarget` receives it

### 49.4.3 DragLayer

`DragLayer` is a custom `ViewGroup` that sits at the root of the launcher's
view hierarchy and intercepts all touch events during a drag:

```java
// src/com/android/launcher3/dragndrop/DragLayer.java
public class DragLayer extends BaseDragLayer<Launcher>
        implements LauncherOverlayCallbacks {

    public static final int ALPHA_INDEX_OVERLAY = 0;
    public static final int ALPHA_INDEX_LOADER = 1;
```

It coordinates:

- Rendering the `DragView` above all other content
- Forwarding touch events to the `DragController`
- Playing drop animations
- Managing folder open/close overlay animations

### 49.4.4 DragView

`DragView` is the floating view that follows the user's finger during a drag:

```java
// src/com/android/launcher3/dragndrop/DragView.java
public class DragView extends FrameLayout {

    public static final int VIEW_ZOOM_DURATION = 150;

    private final View mContent;
    private final int mWidth;
    private final int mHeight;
    private final int mBlurSizeOutline;
    protected final int mRegistrationX;
    protected final int mRegistrationY;
    private final float mInitialScale;
    private final float mEndScale;
    protected final float mScaleOnDrop;
```

The `DragView` uses spring animations for a natural feel:

```java
// Uses SpringAnimation from AndroidX dynamic animation
private SpringAnimation mSpring;
```

The `mRegistrationX/Y` values represent the offset from the touch point to the
drag view's origin, ensuring the view follows the finger naturally.

### 49.4.5 Drop Targets

The `DropTarget` interface defines how views accept drops:

```java
// src/com/android/launcher3/DropTarget.java
public interface DropTarget {
    boolean acceptDrop(DragObject dragObject);
    void onDrop(DragObject dragObject, DragOptions options);
    void onDragEnter(DragObject dragObject);
    void onDragOver(DragObject dragObject);
    void onDragExit(DragObject dragObject);
```

The main drop targets are:

- **`Workspace`** -- accepts icons, shortcuts, widgets on workspace pages
- **`Hotseat`** -- accepts icons in the bottom dock
- **`Folder`** -- accepts icons when dragged over a folder
- **`DeleteDropTarget`** -- removes items from the home screen
- **`SecondaryDropTarget`** -- provides "Uninstall" or "App info" actions

### 49.4.6 SpringLoadedDragController

When the user drags an item and hovers over a workspace page, the
`SpringLoadedDragController` manages page switching with a delay:

```kotlin
// src/com/android/launcher3/dragndrop/SpringLoadedDragController.kt
class SpringLoadedDragController(private val launcher: Launcher) : OnAlarmListener {
    internal val alarm = Alarm().also { it.setOnAlarmListener(this) }
    private var screen: CellLayout? = null

    fun setAlarm(cl: CellLayout?) {
        cancel()
        alarm.setAlarm(
            when {
                cl == null -> ENTER_SPRING_LOAD_CANCEL_HOVER_TIME
                Utilities.isRunningInTestHarness() -> ENTER_SPRING_LOAD_HOVER_TIME_IN_TEST
                else -> ENTER_SPRING_LOAD_HOVER_TIME
            }
        )
        screen = cl
    }

    override fun onAlarm(alarm: Alarm) {
        if (screen != null) {
            with(launcher.workspace) {
                if (!isVisible(screen) && launcher.dragController.mDistanceSinceScroll != 0) {
                    snapToPage(indexOfChild(screen))
                }
            }
        } else {
            launcher.dragController.cancelDrag()
        }
    }

    companion object {
        private const val ENTER_SPRING_LOAD_HOVER_TIME: Long = 500
        private const val ENTER_SPRING_LOAD_HOVER_TIME_IN_TEST: Long = 3000
        private const val ENTER_SPRING_LOAD_CANCEL_HOVER_TIME: Long = 950
    }
}
```

The 500ms hover delay before page switching is a deliberate UX choice to prevent
accidental page navigation during drag operations.

### 49.4.7 System Drag Support

Launcher3 also supports Android's system drag-and-drop API for cross-app drag:

```kotlin
// src/com/android/launcher3/dragndrop/SystemDragController.kt
```

`SystemDragController` handles drag events that originate from outside the launcher
(e.g., dragging a file from another app onto the home screen). It creates
`SystemDragItemInfo` to represent the dragged content and routes it through
the standard drop target mechanism.

### 49.4.8 The Complete Drag Flow

```mermaid
sequenceDiagram
    participant User
    participant BTV as BubbleTextView
    participant LDC as LauncherDragController
    participant DV as DragView
    participant DL as DragLayer
    participant WS as Workspace
    participant SLDC as SpringLoadedDragController
    participant SM as StateManager

    User->>BTV: Long press
    BTV->>LDC: beginDrag()
    LDC->>DV: create DragView
    LDC->>SM: goToState(SPRING_LOADED)
    SM->>WS: shrink workspace

    loop Drag movement
        User->>DL: touchMove(x, y)
        DL->>LDC: onDriverDragMove()
        LDC->>WS: onDragOver(dragObject)
        WS->>WS: showReorderHint()
        WS->>SLDC: setAlarm(targetPage)
    end

    User->>DL: touchUp(x, y)
    DL->>LDC: onDriverDragEnd()
    LDC->>WS: onDrop(dragObject)
    WS->>WS: addItemToCell()
    LDC->>SM: goToState(NORMAL)
    SM->>WS: unshrink workspace
    LDC->>DV: animateDrop()
```

### 49.4.9 Reorder Preview Animation

During drag, when items need to shift to make room, `CellLayout` shows reorder
preview animations:

```java
// src/com/android/launcher3/celllayout/ReorderPreviewAnimation.kt
// src/com/android/launcher3/celllayout/ReorderAlgorithm.java
```

The reorder algorithm computes item configurations that minimize displacement
while fitting the dragged item, and `ReorderPreviewAnimation` smoothly
translates items to their new positions.

---

## 49.5 Recents Integration

### 49.5.1 Launcher as Recents Provider

In modern Android (since Android 10), Launcher3 serves as both the home screen
and the recent-apps provider when the Quickstep module is included. The class
`QuickstepLauncher` extends `Launcher` to add recents functionality:

```java
// quickstep/src/com/android/launcher3/uioverrides/QuickstepLauncher.java
public class QuickstepLauncher extends Launcher {
```

This integration is controlled by the system property and Quickstep's
`TouchInteractionService`. The service intercepts gesture-navigation events.
It routes them to either the launcher (for going home or showing recents) or
the foreground app.

### 49.5.2 Architecture Overview

```mermaid
graph TD
    subgraph "System UI"
        TIS[TouchInteractionService]
        SUI[SystemUI]
    end

    subgraph "Quickstep"
        OCH[OverviewCommandHelper]
        OCO[OverviewComponentObserver]
        ASH[AbsSwipeUpHandler]
        TAM[TaskAnimationManager]
    end

    subgraph "Launcher3 Views"
        QL[QuickstepLauncher]
        RV[RecentsView]
        TV[TaskView]
        OAV[OverviewActionsView]
    end

    SUI -->|gestures| TIS
    TIS -->|commands| OCH
    TIS -->|swipe up| ASH
    OCH -->|toggle/show| RV
    OCO -->|component info| OCH
    ASH -->|animate| TAM
    TAM -->|transition| QL
    QL --> RV
    RV --> TV
    RV --> OAV
```

### 49.5.3 OverviewCommandHelper

`OverviewCommandHelper` manages atomic commands for showing/hiding the recents view:

```kotlin
// quickstep/src/com/android/quickstep/OverviewCommandHelper.kt
class OverviewCommandHelper
@Inject
constructor(
    private val touchInteractionHandler: Provider<TouchInteractionHandler>,
    private val overviewComponentObserver: OverviewComponentObserver,
    private val dispatcherProvider: DispatcherProvider,
    private val displayRepository: DisplayRepository,
    private val taskbarManager: TaskbarManager,
    private val taskAnimationManagerRepository: PerDisplayRepository<TaskAnimationManager>,
    @ElapsedRealtimeLong private val elapsedRealtime: () -> Long,
    private val systemUiProxy: SystemUiProxy,
    private val latencyTracker: LatencyTracker,
) {
    private val coroutineScope =
        CoroutineScope(SupervisorJob() + dispatcherProvider.lightweightBackground)
    private val commandQueue = ConcurrentLinkedDeque<CommandInfo>()
```

In Android 17 the helper is a plain `@Inject` Dagger type. Earlier releases
used an assisted-injected type. The helper does not receive a
`TouchInteractionService` directly. Instead it pulls a
`Provider<TouchInteractionHandler>`, a `PerDisplayRepository<TaskAnimationManager>`,
and a `DisplayRepository`. All of these are display-aware, so a single helper
can drive overview on whichever display the gesture happened. The
`SystemUiProxy` is still a direct constructor parameter.

The command types are:

```kotlin
enum class CommandType {
    SHOW_ALT_TAB,
    HIDE_ALT_TAB,
    /** Toggle between overview and the next task */
    TOGGLE, // Navigate to Overview
    HOME, // Navigate to Home
    /**
     * Toggle between Overview and the previous screen before launching Overview, which can
     * either be a task or the home screen.
     */
    TOGGLE_OVERVIEW_PREVIOUS,
    /** Toggle between Overview and the keyboard-focused Overview task. */
    TOGGLE_WITH_FOCUS,
}
```

The standalone `SHOW_WITH_FOCUS` command was removed in 17; keyboard-focused
overview is now reached through `TOGGLE_WITH_FOCUS`.

### 49.5.4 RecentsView

`RecentsView` is a horizontally-scrolling container for recent task thumbnails:

```java
// quickstep/src/com/android/quickstep/views/RecentsView.java
public abstract class RecentsView<
        CONTAINER_TYPE extends Context & RecentsViewContainer & StatefulContainer<STATE_TYPE>,
        STATE_TYPE extends BaseState<STATE_TYPE>> extends PagedView implements Insettable,
        HighResLoadingState.HighResLoadingStateChangedCallback,
        TaskVisualsChangeListener {
```

The container type parameter is a `Context` that implements
`RecentsViewContainer` and `StatefulContainer`. It is not necessarily an
`Activity`. This is exactly what lets the surface-hosted
`RecentsSurfaceManager` of section 49.5.8 reuse `RecentsView`.

Key features of `RecentsView`:

- **Task cards** are `TaskView` instances showing app thumbnails
- **Clear All** button to dismiss all recent tasks
- **Split screen** initiation by dragging a task to the split placeholder
- **Desktop task views** for windowed/desktop mode tasks
- **Grid-only overview** mode where tasks are shown in a grid layout

In Android 17 `RecentsView` also holds a `DesktopRecentsTransitionController`
(`quickstep/src/com/android/launcher3/desktop/DesktopRecentsTransitionController.kt`),
injected through its `init` path. When a task card is moved into desktop windowing,
`RecentsView` delegates to that controller's `moveToDesktop`. When the
display is an external connected display, it calls `moveToExternalDisplay`.
Both run a `RemoteTransition` named `"RecentsToDesktop"`. This makes the task
animate from the overview grid into a freeform desktop window.

### 49.5.5 TaskView

`TaskView` represents a single recent task:

```kotlin
// quickstep/src/com/android/quickstep/views/TaskView.kt
open class TaskView
@JvmOverloads
constructor(
    context: Context,
    attrs: AttributeSet? = null,
    defStyleAttr: Int = 0,
    defStyleRes: Int = 0,
    // ... border animators, type, and fullscreen draw params
) : FrameLayout(context, attrs), ViewPool.Reusable {
```

Each `TaskView` contains:

- A task thumbnail (rendered from a recent screenshot)
- An icon chip showing the app icon
- An overlay for running state indicators
- Touch handling for launching, dismissing, and split-screen gestures

`GroupedTaskView` extends `TaskView` for split-screen task pairs, showing
two thumbnails side by side.

Inside each task card, `TaskContentView`
(`quickstep/src/com/android/quickstep/task/thumbnail/TaskContentView.kt:63-73`)
wraps `TaskThumbnailView` and the task header. The header renders app icon,
title, and close button via `TaskHeaderUiState`
(`quickstep/src/com/android/quickstep/task/thumbnail/TaskHeaderUiState.kt:21-29`).
By default it inflates the `ConstraintLayout`-based `TaskHeaderView`
(`quickstep/src/com/android/quickstep/views/TaskHeaderView.kt:32-38`). When
`com.android.launcher3.enable_refactor_task_header_view`
(`aconfig/launcher_overview.aconfig:22-26`) is enabled, `TaskContentView` mounts
the Jetpack Compose `TaskHeader` composable
(`quickstep/src/com/android/quickstep/views/composable/TaskHeader.kt:68-86`) in a
`ComposeView` instead.

Within Overview, `TaskViewDragController`
(`quickstep/src/com/android/quickstep/dragdrop/TaskViewDragController.kt:40-94`)
handles intra-overview task drag-and-drop behind
`enable_tasks_drag_and_drop_in_overview`
(`aconfig/launcher_overview.aconfig:50`, enabled in `trunk_staging`).
`DesktopTaskView`
(`quickstep/src/com/android/quickstep/views/DesktopTaskView.kt:416-426,749-754`)
attaches `recentsView.taskViewDragController` as its `OnDragListener` and calls
`recentsView.startTaskDrag(...)` on task-content long press.
`TaskViewDragController.startDrag(...)` builds a `ClipData` payload with the
task ID and user handle and starts a system drag using
`DesktopTaskDragShadowBuilder`.

### 49.5.6 Launcher State Transitions for Recents

The `OVERVIEW` state is added by the Quickstep module:

```java
// quickstep/src/com/android/launcher3/uioverrides/states/OverviewState.java
public class OverviewState extends LauncherState {
```

The `RecentsViewStateController` handles animation between states:

```kotlin
// quickstep/src/com/android/launcher3/uioverrides/RecentsViewStateController.kt
```

Transitions between `NORMAL` and `OVERVIEW` involve:

1. Scaling the workspace down
2. Fading in the recents view
3. Showing/hiding overview action buttons
4. Adjusting the taskbar state

### 49.5.7 Gesture Navigation Flow

```mermaid
sequenceDiagram
    participant User
    participant NavBar as Navigation Bar
    participant TIS as TouchInteractionService
    participant ASH as AbsSwipeUpHandler
    participant QL as QuickstepLauncher
    participant RV as RecentsView

    User->>NavBar: Swipe up from bottom
    NavBar->>TIS: Gesture detected
    TIS->>ASH: create handler
    ASH->>ASH: Track finger movement

    alt Quick swipe (go home)
        ASH->>QL: goToState(NORMAL)
        QL->>QL: Show home screen
    else Slow swipe (show recents)
        ASH->>QL: goToState(OVERVIEW)
        QL->>RV: Show recents view
        RV->>RV: Layout task cards
    else Hold (app switch)
        ASH->>QL: goToState(QUICK_SWITCH)
        QL->>RV: Show task switcher
    end
```

### 49.5.8 Surface-Hosted Recents: RecentsSurfaceManager

Historically overview was hosted by an `Activity` (`RecentsActivity` in the
fallback case, or `QuickstepLauncher` in the launcher case). For desktop
windowing and connected displays, Android 17 hosts overview in a standalone
surface rather than an activity. In Android 17 QPR2 the `RecentsWindow*` classes
were renamed to `RecentsSurface*` (`RecentsSurfaceManager` and siblings). The
host is `RecentsSurfaceManager`:

```kotlin
// quickstep/src/com/android/quickstep/window/RecentsSurfaceManager.kt
@PerDisplaySingleton
class RecentsSurfaceManager
@Inject
constructor(
    @WindowContext private val windowContext: Context,
    private val recentsSurfaceInterface: RecentsSurfaceInterface,
    private val recentsSurfaceTracker: RecentsSurfaceTracker,
    wallpaperColorHints: WallpaperColorHints,
    private val systemUiProxy: SystemUiProxy,
    recentsModel: RecentsModel,
    private val screenOnTracker: ScreenOnTracker,
    desktopState: DesktopState,
    displayController: DisplayController,
    @Ui private val uiExecutor: LooperExecutor,
    invariantDeviceProfile: InvariantDeviceProfile,
    lifeCycle: PerDisplayCleanupTask,
    @Named(WindowBlurStateConstants.WINDOW_BLUR_STATE)
    private val blurState: ListenableRef<Boolean>,
    // ...
) :
    RecentsSurfaceContext(windowContext, wallpaperColorHints.hints, invariantDeviceProfile),
    RecentsViewContainer,
    StatefulContainer<RecentsState>,
    ComponentCallbacks {
```

`RecentsSurfaceManager` does not use an `Activity`. It builds its own view tree
with a `SurfaceControlViewHost` driven by a `WindowlessWindowManager`. It owns a
`StateManager<RecentsState, RecentsSurfaceManager>` independent of
`LauncherState`. It also implements `RecentsViewContainer`, so the `RecentsView`
and `TaskView` machinery from section 49.5.4 renders inside it. Because it
implements `ComponentCallbacks`, it reacts to configuration changes per display.

#### Overview Host Variants

```mermaid
graph TD
    subgraph "Activity-hosted overview"
        QL2[QuickstepLauncher / RecentsActivity]
    end
    subgraph "Surface-hosted overview (17)"
        RSM[RecentsSurfaceManager]
        SCVH["SurfaceControlViewHost (WindowlessWindowManager)"]
        SRV[SurfaceRecentsView]
    end
    RVC[RecentsViewContainer interface]
    RV3[RecentsView / TaskView]

    QL2 -.implements.-> RVC
    RSM -.implements.-> RVC
    RSM --> SCVH
    SCVH --> SRV
    SRV --> RV3
    RVC --> RV3
```

Host selection is gated by `RecentsSurfaceFlags`
(`quickstep/src/com/android/quickstep/window/RecentsSurfaceFlags.kt:23-39`),
whose `enableLauncherOverviewInWindow` and `enableFallbackOverviewInWindow`
`DesktopExperienceFlag` fields wrap the `enable_launcher_overview_in_window` and
`enable_fallback_overview_in_window` aconfig flags. A per-display
`RecentsSurfaceManager` is tracked by `RecentsSurfaceTracker`
(`quickstep/src/com/android/quickstep/window/RecentsSurfaceTracker.kt:27`, a
`ContextTracker`). It works with the `DisplayModel` and `PerDisplayComponent`
machinery described in section 49.6. The matching gesture handler is
`RecentsSurfaceSwipeHandler`
(`quickstep/src/com/android/quickstep/window/RecentsSurfaceSwipeHandler.java`),
the surface-hosted counterpart to `AbsSwipeUpHandler`. Surface state changes log
through `RecentsSurfaceProtoLogProxy`
(`protolog/src/com/android/quickstep/util/RecentsSurfaceProtoLogProxy.java:43-46`)
when `enable_recents_window_proto_log` (`cp3a` enabled) is on.

### 49.5.9 Desktop App-Launch Transitions

When desktop windowing is active, an app launch from the home screen or
taskbar should animate the new window into a freeform desktop position. It
should not animate to full screen. Android 17 adds a dedicated transition package,
`com.android.launcher3.desktop`. `DesktopAppLaunchTransitionManager`
(`quickstep/src/com/android/launcher3/desktop/DesktopAppLaunchTransitionManager.kt`)
registers a `RemoteTransition` with SystemUI for freeform task opens and for the
window-limit "unminimize" case:

```kotlin
// quickstep/src/com/android/launcher3/desktop/DesktopAppLaunchTransitionManager.kt
fun registerTransitions() {
    if (!shouldRegisterTransitions()) return
    remoteWindowLimitUnminimizeTransition =
        RemoteTransition(/* ... unminimize runner ... */)
    systemUiProxy.registerRemoteTransition(remoteWindowLimitUnminimizeTransition)
}

private fun shouldRegisterTransitions(): Boolean =
    DesktopModeStatus.canEnterDesktopMode(context)
```

The actual animation is described by `DesktopAppLaunchTransition`
(`quickstep/src/com/android/launcher3/desktop/DesktopAppLaunchTransition.kt`),
whose `AppLaunchType` enum distinguishes a fresh `LAUNCH` from an `UNMINIMIZE`,
and `DesktopAppLaunchAnimatorHelper`
(`quickstep/src/com/android/launcher3/desktop/DesktopAppLaunchAnimatorHelper.kt`)
builds the per-window animators. `QuickstepTransitionManager` wires this in. In
its remote-transition path it checks `isDesktopAppLaunch(...)`. When the result
is true, it returns `createDesktopAppLaunchRemoteTransition(...)`. So a home-screen
icon tap in desktop mode plays the desktop launch animation. The whole path is gated by
`DesktopModeStatus.canEnterDesktopMode()` and the
`desktop_homescreen_icons_applaunch_transitions` flag, so on phones the classic
full-screen launch animation is unchanged.

---

## 49.6 Taskbar

### 49.6.1 Taskbar Architecture

The taskbar is a persistent navigation element on large screens (tablets,
foldables, desktop mode). It exists as a separate window managed by
`TaskbarActivityContext`:

```java
// quickstep/src/com/android/launcher3/taskbar/TaskbarActivityContext.java
public class TaskbarActivityContext extends BaseTaskbarContext {
```

On the primary display the taskbar window is of type `TYPE_NAVIGATION_BAR`.
This places it at the same system UI level as the navigation bar. On a secondary
(connected) display it uses `TYPE_NAVIGATION_BAR_PANEL` instead
(`createAllWindowParams()` picks the type via `isPrimaryDisplay()`). It uses
`FLAG_NOT_FOCUSABLE` to avoid stealing input focus from foreground apps.

There is one `TaskbarActivityContext` per display. In Android 17 the higher-level
lifecycle (creating and destroying taskbars as displays come and go) is owned by
the `TaskbarManager` interface and its `DisplayModel`-backed implementation.
Section 49.6.7 covers that per-display architecture.

### 49.6.2 Taskbar Controller Architecture

The taskbar uses a complex controller architecture where each aspect is managed
by a dedicated controller:

```mermaid
graph TD
    TAC[TaskbarActivityContext] --> TC[TaskbarControllers]

    subgraph StashAndUI["Visibility & Stashing"]
        direction TB
        TSC[TaskbarStashController] ~~~ SHVC[StashedHandleViewController] ~~~ TASC[TaskbarAutohideSuspendController] ~~~ LTUC[LauncherTaskbarUIController]
    end

    subgraph InputAndLayout["Input, Buttons & Insets"]
        direction TB
        TDC[TaskbarDragController] ~~~ TDLC[TaskbarDragLayerController] ~~~ NBVC[NavbarButtonsViewController] ~~~ TIC[TaskbarInsetsController]
    end

    subgraph ModesAndOverlays["Modes, Policy & Overlays"]
        direction TB
        TDMC[TaskbarDesktopModeController] ~~~ TIPC[TaskbarInteractionPolicyController] ~~~ TRAC[TaskbarRemoteAppsController] ~~~ CBC[CueBarController]
    end

    TC --> StashAndUI
    TC --> InputAndLayout
    TC --> ModesAndOverlays
```

Key controllers:

- **`TaskbarStashController`** -- manages stashing/unstashing the taskbar
- **`StashedHandleViewController`** -- manages the small handle shown when stashed
- **`NavbarButtonsViewController`** -- manages the back/home/recents buttons
- **`TaskbarDragController`** -- handles drag from taskbar to workspace
- **`TaskbarInsetsController`** -- reports insets to the system
- **`TaskbarInteractionPolicyController`** -- centralizes drag, long-press, right-click, and split-select gating
- **`TaskbarRemoteAppsController`** -- drives the optional taskbar remote-apps button
- **`CueBarController`** -- hosts the Proactive Assistance Cue Bar overlay

### 49.6.3 StashedHandleViewController

When the taskbar is stashed (hidden), a small handle is displayed that can be
swiped to reveal it:

```java
// quickstep/src/com/android/launcher3/taskbar/StashedHandleViewController.java
public class StashedHandleViewController
        implements TaskbarControllers.LoggableTaskbarController, NavHandle {

    public static final int ALPHA_INDEX_STASHED = 0;
    public static final int ALPHA_INDEX_HOME_DISABLED = 1;
    public static final int ALPHA_INDEX_HIDDEN_WHILE_DREAMING = 2;
    public static final int ALPHA_INDEX_NUDGED = 3;
    public static final int ALPHA_INDEX_ALL_SET_TRANSITION = 4;
    public static final int ALPHA_INDEX_CUEBAR_HIDDEN = 5;
    private static final int NUM_ALPHA_CHANNELS = 6;
```

The stashed handle has multiple alpha channels that control its visibility
in different scenarios. The handle uses region sampling to adapt its color
to the underlying content.

### 49.6.4 Taskbar on Different Form Factors

The taskbar adapts to different device types:

| Form Factor | Behavior |
|---|---|
| **Phone** | No taskbar; uses gesture nav bar |
| **Tablet** | Persistent taskbar with app icons |
| **Foldable** | Taskbar appears in unfolded state |
| **Desktop mode** | Full-featured taskbar with overflow |
| **Connected display** | Separate taskbar per display |

`TaskbarDesktopModeController`
(`quickstep/src/com/android/launcher3/taskbar/TaskbarDesktopModeController.kt`)
handles desktop-specific behavior. It registers itself as a
`DesktopVisibilityController.DesktopVisibilityListener` and exposes per-display
queries that the rest of the taskbar reads:

- `isInDesktopMode(displayId)` and `isInDesktopModeAndNotInOverview(displayId)`,
  delegating to the app-singleton `DesktopVisibilityController`
  (`quickstep/src/com/android/launcher3/statehandlers/DesktopVisibilityController.kt`)
- `shouldShowDesktopTasksInTaskbar(displayId)`, which decides whether running
  desktop tasks appear in the taskbar (true in desktop mode or on a freeform
  display)
- `onTaskbarCornerRoundingUpdate(...)`, which animates the taskbar's corner
  radius when an adjacent desktop window needs rounding
- a `DisplayController` listener so it re-evaluates state when the display
  configuration changes

Note that the controller is constructed per `TaskbarActivityContext`, so each
display's taskbar gets its own desktop-mode controller scoped to that display.

### 49.6.5 Taskbar-Launcher Communication

The taskbar communicates with the launcher through `LauncherTaskbarUIController`:

```java
// quickstep/src/com/android/launcher3/taskbar/LauncherTaskbarUIController.java
```

This controller synchronizes:

- Icon state between taskbar and launcher
- Stash state based on launcher state changes
- Drag operations between taskbar and workspace
- All-apps page progress for smooth transitions

### 49.6.6 Taskbar Icon Population

Taskbar icons are loaded from the same model as the hotseat. The
`TaskbarInteractor` manages the data flow:

```kotlin
// quickstep/src/com/android/launcher3/taskbar/TaskbarInteractor.kt
```

Running app state is tracked and displayed as a dot indicator under running
app icons, using `BubbleTextView.RunningAppState`:

```java
// src/com/android/launcher3/BubbleTextView.java
public enum RunningAppState {
    NOT_RUNNING,
    RUNNING,
    MINIMIZED,
}
```

### 49.6.7 Per-Display Taskbar

On phones there is one taskbar (or none). Desktop windowing and connected
displays mean that a device can show several displays with system decorations at once.
Each of these displays needs its own taskbar. Android 17 makes the taskbar per-display by
splitting the manager into an interface plus an implementation and giving the
implementation a `DisplayModel`. `TaskbarManager`
(`quickstep/src/com/android/launcher3/taskbar/TaskbarManager.kt`) is now an
interface whose methods take a `displayId`, for example:

```kotlin
// quickstep/src/com/android/launcher3/taskbar/TaskbarManager.kt
interface TaskbarManager {
    fun getTaskbarForDisplay(displayId: Int): TaskbarActivityContext?
    fun setWallpaperVisible(displayId: Int, isVisible: Boolean)
    fun onSystemUiFlagsChanged(@SystemUiStateFlags systemUiStateFlags: Long, displayId: Int)
    fun getTaskbarInteractor(displayId: Int): TaskbarInteractor?
    // ...
}
```

The concrete logic lives in `TaskbarManagerImpl`
(`quickstep/src/com/android/launcher3/taskbar/TaskbarManagerImpl.java`, reached
through the `TaskbarManagerImplWrapper`), which owns a
`DisplayModel<PerDisplayTaskbarResource>`:

```java
// quickstep/src/com/android/launcher3/taskbar/TaskbarManagerImpl.java
private final DisplayModel<PerDisplayTaskbarResource> mResources;
```

Each `PerDisplayTaskbarResource`
(`quickstep/src/com/android/launcher3/taskbar/PerDisplayTaskbarResource.kt`)
implements `DisplayModel.DisplayResource` and owns one display's
`TaskbarActivityContext`, its root layout, window-manager view, and an
`isExternalDisplay` flag. The `DisplayModel`
(`quickstep/src/com/android/quickstep/DisplayModel.kt`) is the generic registry
that creates a resource when a display gains system decorations
(`onDisplayAddSystemDecorations`) and tears it down on
`onDisplayRemoved`/`onDisplayRemoveSystemDecorations`:

```kotlin
// quickstep/src/com/android/quickstep/DisplayModel.kt
class DisplayModel<RESOURCE_TYPE : DisplayResource>
@AssistedInject
constructor(/* ... */) : DisplayDecorationListener, SafeCloseable {
    override fun onDisplayAddSystemDecorations(displayId: Int) { storeDisplayResource(displayId) }
    override fun onDisplayRemoved(displayId: Int) { deleteDisplayResource(displayId) }
    fun getDisplayResource(displayId: Int): RESOURCE_TYPE? { /* ... */ }
    fun forEach(callback: Consumer<RESOURCE_TYPE>) { /* ... */ }
    interface DisplayResource { fun cleanup(); fun dump(prefix: String, writer: PrintWriter) }
}
```

This per-display model is shared infrastructure. The taskbar uses it for its
`PerDisplayTaskbarResource`s, and as shown in section 49.5.8 the same kind of
display tracking governs the per-display `RecentsSurfaceManager`. Dagger backs it
with a `PerDisplayComponent`/`PerDisplaySingleton` scope
(`quickstep/src/com/android/launcher3/dagger/PerDisplayComponent.kt`). So each
display's controllers are injected into a subgraph scoped to that display. They
are cleaned up via `PerDisplayCleanupTask` when the display goes away.

```mermaid
graph TD
    TM[TaskbarManager interface] --> TMW[TaskbarManagerImplWrapper]
    TMW --> TMI[TaskbarManagerImpl]
    TMI --> DM["DisplayModel&lt;PerDisplayTaskbarResource&gt;"]
    DM --> R0["PerDisplayTaskbarResource (display 0)"]
    DM --> R1["PerDisplayTaskbarResource (external display)"]
    R0 --> TAC0[TaskbarActivityContext]
    R1 --> TAC1[TaskbarActivityContext]
    TAC0 --> C0[TaskbarControllers]
    TAC1 --> C1[TaskbarControllers]
```

Whether a connected display gets its own taskbar at all is gated by
`enable_taskbar_connected_displays`
(`frameworks/base/core/java/android/window/flags/lse_desktop_experience.aconfig`,
namespace `lse_desktop_experience`). When the flag is off, the per-display path
above still runs. But only the primary display's taskbar is created.

Two desktop-class taskbar features round this out. When more recent apps are
open than fit on the taskbar, `TaskbarOverflowView`
(`quickstep/src/com/android/launcher3/taskbar/TaskbarOverflowView.java`) draws an
overflow item. The item collapses the surplus icons into one chip and expands
them on tap. It is gated by `enable_taskbar_overflow` (same
`lse_desktop_experience` namespace). The keyboard task switcher is `KeyboardQuickSwitchController`
(`quickstep/src/com/android/launcher3/taskbar/KeyboardQuickSwitchController.java`,
with its `KeyboardQuickSwitchView` and `KeyboardQuickSwitchViewController`), the
Alt+Tab switcher that cycles through recent tasks. Its
`enable_alt_tab_kqs_flatenning` flag (read through `TaskbarDesktopExperienceFlags`)
flattens the switcher so the apps are shown in a single non-grouped list.

### 49.6.8 Interaction Policy, Recent Apps Cache, and Remote Apps

Android 17 QPR2 adds three targeted additions to the taskbar controller layer:

- **`TaskbarInteractionPolicyController`**
  (`quickstep/src/com/android/launcher3/taskbar/TaskbarInteractionPolicyController.kt:33-166`):
  Gated by `com.android.window.flags.disable_taskbar_icon_menu_in_split_select`,
  it combines `LauncherState`, `RecentsState`, and `SplitSelectionListener`
  signals. It publishes `disallowGlobalDrag`, `disallowLongClick`,
  `allowInitialSplitSelection`, and `disallowRightClick` from one source of
  truth.
- **`TaskbarRecentAppsIconCache`**
  (`quickstep/src/com/android/launcher3/taskbar/TaskbarRecentAppsIconCache.kt:34-116`):
  Extracted from `TaskbarRecentAppsController`, it delegates per-task icon
  loading to `TaskIconCache` on `getTaskbarUiThread()`. It also caches a badged
  desktop icon for `DesktopTask` items via `fetchDesktopIcon(...)`. Alongside
  this cache, `TaskbarRecentAppsController`
  (`quickstep/src/com/android/launcher3/taskbar/TaskbarRecentAppsController.kt:537-544,708-717`)
  deduplicates `SplitTask` groups against `AppPairInfo` hotseat entries and
  fetches desktop icons when `shouldShowDesktopTasksInTaskbar()` is false.
- **Remote Apps button**
  (`quickstep/src/com/android/launcher3/taskbar/remoteapps/`): Gated by
  `com.android.launcher3.enable_taskbar_remote_apps`
  (`aconfig/launcher.aconfig:678-682`). When enabled,
  `TaskbarActivityContext.java:460-463` instantiates
  `TaskbarRemoteAppsController` (`TaskbarRemoteAppsController.kt:26-42`), which
  observes `RemoteAppsPackageProvider` (`RemoteAppsPackageProvider.kt:48-85`).
  The provider tracks `R.string.remote_apps_package_name` across package and
  task-stack updates and drives `TaskbarRemoteAppsButtonContainer`
  (`TaskbarRemoteAppsButtonContainer.kt:34-95`) inside `TaskbarView`.

### 49.6.9 Ambient Cue Bar and `cuebarlib` Extraction

In Android 17 QPR2, Launcher3 extracts its reusable Cue Bar (Proactive
Assistance) UI, ViewModel, domain interactor, and loggers into a shared
library at `frameworks/libs/systemui/cuebarlib/`. `Launcher3` links this target
as `"cuebarlib"` in `Android.bp:232`.

The extracted `com.android.cuebar` package supplies:

- **`ActionModel`**
  (`frameworks/libs/systemui/cuebarlib/src/com/android/cuebar/data/ActionModel.kt:24-48`):
  the `@ProvidesInterface` action data model
- **`AmbientCueInteractor`**
  (`frameworks/libs/systemui/cuebarlib/src/com/android/cuebar/domain/interactor/AmbientCueInteractor.kt:33`)
  and **`AmbientCueViewModel`** (`ui/viewmodel/AmbientCueViewModel.kt:55-96`):
  state management for pill visibility, expansion, and education states
- **`AmbientCueContainer`** (`ui/AmbientCueContainer.kt:64`) and
  **`EnergyEffectsModifier`** (`ui/compose/modifier/EnergyEffectsModifier.kt`):
  the Jetpack Compose pill container and shader/background modifier
- **`AmbientCueLogger`** and **`AmbientCueAceLogger`**: telemetry adapters

On the Quickstep side, `CueBarController`
(`quickstep/src/com/android/launcher3/taskbar/CueBarController.kt:65-190`),
gated by `cueBarAceMigration` (with `enableCueBarDesktopFormFactor` for desktop
sizing), mounts `AmbientCueContainer` in a `ComposeView` and binds
`AmbientCueRepositoryImpl`
(`quickstep/src/com/android/quickstep/cuebar/data/repository/AmbientCueRepositoryImpl.kt:114`).

### 49.6.10 Taskbar Threading, Transitions, and Customization

Four `cp3a` and `cp4a` flags modernize taskbar concurrency, animations, recent
tasks, and container layout:

- **Dedicated `@TaskbarUi` thread (`enable_taskbar_ui_thread`, `cp3a`)**:
  `TaskbarUi`
  (`modules/concurrent/src/com/android/launcher3/concurrent/annotations/TaskbarUi.kt:23-26`)
  qualifies executors and coroutine dispatchers backed by
  `Executors.getTaskbarUiThread()`
  (`src/com/android/launcher3/util/Executors.java:87-88,140-142`). When
  `enable_taskbar_ui_thread` (`aconfig/launcher.aconfig:287-291`) is true,
  taskbar UI work runs on a dedicated `TASKBAR_UI_THREAD` instead of
  `MAIN_EXECUTOR`. Cross-thread bridges reverse the hop: `TaskbarInteractor`
  (`quickstep/src/com/android/launcher3/taskbar/TaskbarInteractor.kt:41-99`)
  dispatches onto `getTaskbarUiThread()`, while `LauncherInteractor`
  (`quickstep/src/com/android/launcher3/LauncherInteractor.kt:54`) posts
  `QuickstepLauncher` calls onto `MAIN_EXECUTOR` (or `IMMEDIATE_EXECUTOR` when
  disabled). Shared app-singleton state such as
  `DesktopVisibilityController.displaysDesksConfigsMap`
  (`quickstep/src/com/android/launcher3/statehandlers/DesktopVisibilityController.kt:255-264`)
  synchronizes reads and writes under `enableTaskbarUiThread()`.
- **`TransitionManager`-based animations (`enable_taskbar_transition_manager`,
  `cp4a`)**: `TaskbarViewController`
  (`quickstep/src/com/android/launcher3/taskbar/TaskbarViewController.java:492-495,657-660,1064-1066,1605-1662`)
  replaces `LayoutTransition` factories with `TaskbarTransitionProvider`
  (`quickstep/src/com/android/launcher3/taskbar/TaskbarTransitionProvider.kt:49-92`)
  and `TransitionManager.beginDelayedTransition(...)`. It skips pinning
  X-translation updates while `mIsTransitionRunning` is true and cancels active
  transitions in `onDestroy()`.
- **Recent apps in taskbar (`enable_recents_in_taskbar`, `cp3a`)**:
  `TaskbarRecentAppsController`
  (`quickstep/src/com/android/launcher3/taskbar/TaskbarRecentAppsController.kt:91,527-529`)
  and `TaskbarFeatureEvaluator`
  (`quickstep/src/com/android/launcher3/taskbar/customization/TaskbarFeatureEvaluator.kt:62-63`)
  read `com.android.systemui.shared.Flags.enableRecentsInTaskbar()`. When enabled,
  the taskbar displays recent tasks outside desktop mode and cancels pending
  icon requests during `fetchIcons()`. `QuickstepTransitionManager.java:2218` and
  `DeviceProfile.kt:483` also adjust animations and spacing for taskbar recents.
- **Taskbar customization framework (`enable_taskbar_customization`, `cp3a`)**:
  The `taskbar/customization/` package
  (`aconfig/launcher.aconfig:68-72`) defines `CustomizableTaskbarView`
  (`quickstep/src/com/android/launcher3/taskbar/customization/CustomizableTaskbarView.kt:29-40`),
  `TaskbarContainers` (`TaskbarContainers.kt:20-27`), and
  `TaskbarIconContainersCoordinator`
  (`TaskbarIconContainersCoordinator.kt:25-74`). The coordinator uses a priority
  queue over `TaskbarRecentsAppsIconContainer` and
  `TaskbarPinnedAppIconContainer` to assign overflowing icon counts per
  container.

---

## 49.7 Search Integration

### 49.7.1 Search Architecture

The All Apps drawer includes an integrated search system with a pluggable architecture:

```mermaid
graph TD
    subgraph "UI Layer"
        ACL[AppsSearchContainerLayout]
        SRV[SearchRecyclerView]
    end

    subgraph "Controller"
        AASBC[AllAppsSearchBarController]
        STC[SearchTransitionController]
    end

    subgraph "Algorithm"
        SA[SearchAlgorithm Interface]
        DASA[DefaultAppSearchAlgorithm]
        ExtSearch[External Search Provider]
    end

    subgraph "Adapter"
        SAP[SearchAdapterProvider]
        DSAP[DefaultSearchAdapterProvider]
    end

    ACL --> AASBC
    AASBC --> SA
    SA --> DASA
    SA -.-> ExtSearch
    SRV --> SAP
    SAP --> DSAP
```

### 49.7.2 AllAppsSearchBarController

The search bar controller manages text input and search dispatching:

```java
// src/com/android/launcher3/allapps/search/AllAppsSearchBarController.java
public class AllAppsSearchBarController
        implements TextWatcher, OnEditorActionListener,
        ExtendedEditText.OnBackKeyListener {

    protected SearchAlgorithm<AdapterItem> mSearchAlgorithm;
    protected SearchCallback<AdapterItem> mCallback;
    protected ExtendedEditText mInput;
    protected String mQuery;
```

Initialization connects the controller to the search algorithm and UI:

```java
public final void initialize(
        SearchAlgorithm<AdapterItem> searchAlgorithm,
        ExtendedEditText input,
        ActivityContext launcher,
        SearchCallback<AdapterItem> callback) {
    mCallback = callback;
    mLauncher = launcher;
    mInput = input;
    mInput.addTextChangedListener(this);
    mInput.setOnEditorActionListener(this);
    mInput.setOnBackKeyListener(this);
    mSearchAlgorithm = searchAlgorithm;
}
```

### 49.7.3 SearchAlgorithm Interface

The `SearchAlgorithm` interface allows different search implementations:

```java
// src/com/android/launcher3/search/SearchAlgorithm.java
public interface SearchAlgorithm<T> {
    void doSearch(String query, SearchCallback<T> callback);
    void cancel(boolean interruptActiveRequests);
}
```

### 49.7.4 DefaultAppSearchAlgorithm

The built-in search performs case-insensitive title matching:

```java
// src/com/android/launcher3/allapps/search/DefaultAppSearchAlgorithm.java
public class DefaultAppSearchAlgorithm implements SearchAlgorithm<AdapterItem> {

    private static final int MAX_RESULTS_COUNT = 5;

    @Override
    public void doSearch(String query, SearchCallback<AdapterItem> callback) {
        mAppState.getModel().enqueueModelUpdateTask(
            (taskController, dataModel, apps) -> {
                ArrayList<AdapterItem> result = getTitleMatchResult(apps.data, query);
                if (mAddNoResultsMessage && result.isEmpty()) {
                    result.add(getEmptyMessageAdapterItem(query));
                }
                mResultHandler.post(() -> callback.onSearchResult(query, result));
            });
    }
```

The search runs on the model thread to safely access `AllAppsList.data`, then
delivers results back on the main thread. `StringMatcherUtility` provides the
matching logic, supporting substring matching with word boundary awareness.

### 49.7.5 Search Transition

When the user types a search query, `SearchTransitionController` animates
the All Apps view from the alphabetical list to search results:

```java
// src/com/android/launcher3/allapps/SearchTransitionController.java
```

The transition involves:

1. Hiding the alphabetical fast scroller
2. Switching the RecyclerView adapter to the search adapter
3. Animating the tab indicator off-screen
4. Adjusting the header height

### 49.7.6 External Search Providers

Launcher3 supports external search via `SearchUiManager`:

```java
// src/com/android/launcher3/allapps/SearchUiManager.java
```

OEMs and Google Search can provide custom search experiences by implementing
the `AllAppsSearchUiDelegate` interface, which controls:

- The search input layout
- The search result adapter
- The search algorithm implementation

The `qsb/` package provides the Quick Search Bar integration on the workspace,
which is a separate search entry point that typically launches Google Search.

To resolve the active on-device search engine, `Modules.provideSearchRoleApi()`
(`quickstep/src/com/android/launcher3/dagger/Modules.kt:288-294`) checks
`Flags.useSearchRoleForOse()` (`aconfig/launcher.aconfig:933-937`, enabled in
`cp4a`). When enabled, Dagger provides `SearchRoleApiImpl`
(`src/com/android/launcher3/qsb/SearchRoleApi.kt:90-130`), which queries
`RoleManager.ROLE_SEARCH_ENGINE` and `SearchManager`, instead of
`SecureSettingsRoleApiImpl` (which reads `Settings.Secure`).

On the platform side, `SearchUiManagerService`
(`frameworks/base/services/searchui/java/com/android/server/searchui/SearchUiManagerService.java:51-102`)
delegates system search sessions to per-user `SearchUiService` providers. It
binds those providers through `SearchUiPerUserService`
(`SearchUiPerUserService.java:46-69`) and `RemoteSearchUiService`
(`RemoteSearchUiService.java:34-72`). Chapter 51 (`51-ai-appfunctions.md`)
catalogs this delegation architecture.

### 49.7.7 App Prediction and the AppPredictionService

Launcher3 does not supply the suggested apps that fill the prediction row at
the top of All Apps. It also does not supply the predicted slots in the Hotseat. Launcher3 is the client
of a system `AppPredictionService`; a separate app supplies the predictions.

On the Launcher side, `QuickstepModelDelegate` opens prediction sessions through
the framework `AppPredictor` API, one per surface, tagged with a UI surface string:

**Source file**: `quickstep/src/com/android/launcher3/model/QuickstepModelDelegate.java`

```java
// QuickstepModelDelegate.recreatePredictors()
mAllPredictionAppsState.registerPredictor(mContext,
        new AppPredictionContext.Builder(mContext)
            .setUiSurface("home")          // All Apps prediction row
            .setPredictedTargetCount(mIDP.numDatabaseAllAppsColumns)
            .build(),
        mModel, PredictionUpdateTask::new);
// ... and a second session with setUiSurface("hotseat")
```

Each launch is reported back to the service as an `AppTargetEvent`. The service
pushes a fresh list of `AppTarget`s. Launcher3 renders them through
`appprediction/PredictionRowView.java` (All Apps) and the hotseat predictor.

The service behind these sessions is selectable by the device. AOSP ships a minimal
reference implementation in `packages/apps/OnDeviceAppPrediction`, package
`com.android.apppredictionservice`. Its single class, `PredictionService`, extends
`android.service.appprediction.AppPredictionService` and is registered for the
`android.service.appprediction.AppPredictionService` action:

**Source file**: `packages/apps/OnDeviceAppPrediction/src/com/android/apppredictionservice/PredictionService.java`

```java
public class PredictionService extends AppPredictionService {
    @Override
    public void onCreatePredictionSession(
            AppPredictionContext context, AppPredictionSessionId sessionId) {
        if (context.getUiSurface().equals("home")
                || context.getUiSurface().equals("overview")) {
            activeLauncherSessions.add(sessionId);
            postPredictionUpdate(sessionId);
        }
    }
}
```

Its logic is deliberately simple. It keeps the five most recently launched apps.
On first boot it seeds them from the default calendar, gallery, maps, email, and
browser handlers. It moves an app to the front of the list on each `onAppTargetEvent`.

There is no on-device model. A production build replaces this with a Google or OEM
predictor that ranks by usage history and context. The reference app exists so the
prediction row has something to show on a stock AOSP image. Its `README` notes that
the project is unsupported and slated for removal from the manifest.

For workspace and lock-screen Smartspace cards, `SmartspaceManagerService`
(`frameworks/base/services/smartspace/java/com/android/server/smartspace/SmartspaceManagerService.java:55-106`)
routes sessions to per-user `SmartspaceService` implementations. It manages each
user binding via `SmartspacePerUserService` (`SmartspacePerUserService.java:47-68`)
and `RemoteSmartspaceService` (`RemoteSmartspaceService.java:32-66`). Chapter 51
(`51-ai-appfunctions.md`) documents this per-user intelligence delegation model.

---

## 49.8 Folder System

### 49.8.1 Folder Architecture

Folders allow grouping multiple app icons. The system involves three key components:

```mermaid
graph TD
    subgraph "Workspace Representation"
        FI[FolderIcon]
        PB[PreviewBackground]
        PIM[PreviewItemManager]
    end

    subgraph "Open Folder View"
        F[Folder]
        FPV[FolderPagedView]
        FNE[FolderNameEditText]
    end

    subgraph "Data"
        FInfo[FolderInfo]
        FGO[FolderGridOrganizer]
        FNP[FolderNameProvider]
    end

    FI -->|on tap| F
    FI --> PB
    FI --> PIM
    F --> FPV
    F --> FNE
    FI --> FInfo
    FPV --> FGO
    FNP -->|suggests names| FNE
```

### 49.8.2 FolderIcon

`FolderIcon` is the view displayed on the workspace representing a folder:

```java
// src/com/android/launcher3/folder/FolderIcon.java
public class FolderIcon extends FrameLayout implements FloatingIconViewCompanion,
        DraggableView, Reorderable, Poppable {

    @Thunk ActivityContext mActivity;
    @Thunk Folder mFolder;
    public FolderInfo mInfo;
    static final int DROP_IN_ANIMATION_DURATION = 400;
    public static final boolean SPRING_LOADING_ENABLED = true;
    private static final int ON_OPEN_DELAY = 800;
```

The icon displays a preview of up to 4 items (controlled by
`MAX_NUM_ITEMS_IN_PREVIEW`) in a clipped layout managed by
`ClippedFolderIconLayoutRule`:

```java
// src/com/android/launcher3/folder/ClippedFolderIconLayoutRule.java
public static final int MAX_NUM_ITEMS_IN_PREVIEW = 4;
private static final float MAX_RADIUS_DILATION = 0.25f;
public static final float ICON_OVERLAP_FACTOR = 1 + (MAX_RADIUS_DILATION / 2f); // 1.125
```

When an item is dragged over a `FolderIcon`, spring loading causes the folder
to open after an 800ms delay (`ON_OPEN_DELAY`).

### 49.8.3 FolderInfo: The Data Model

`FolderInfo` holds the folder's contents:

```java
// src/com/android/launcher3/model/data/FolderInfo.java
public class FolderInfo extends CollectionInfo {
    public FolderNameInfos suggestedFolderNames;
    private final ArrayList<ItemInfo> contents = new ArrayList<>();
    // ... accessed through getContents()
```

The `contents` list is private and reached through `getContents()`;
`suggestedFolderNames` is a `FolderNameInfos` (which can hold several ranked label
candidates), not a plain `CharSequence`. The `willAcceptItemType` static method
determines which item types can be placed in a folder:

```java
public static boolean willAcceptItemType(int itemType) {
    return itemType == ITEM_TYPE_APPLICATION
            || itemType == ITEM_TYPE_DEEP_SHORTCUT
            || itemType == ITEM_TYPE_APP_GROUP;
}
```

### 49.8.4 Folder: The Open View

`Folder` is an `AbstractFloatingView` that appears when a folder icon is tapped:

```java
// src/com/android/launcher3/folder/Folder.java
public class Folder extends AbstractFloatingView implements
        ClipPathView, DragSource, DragListener {
```

The `Folder` view tracks its own open/close lifecycle with an `@IntDef` over three
states (there is no notion of distinct "folder types" here):

```java
// src/com/android/launcher3/folder/Folder.java
public static final int STATE_CLOSED = 0;
public static final int STATE_ANIMATING = 1;
public static final int STATE_OPEN = 2;

@IntDef({STATE_CLOSED, STATE_ANIMATING, STATE_OPEN})
public @interface FolderState {}
```

The folder view includes:

- A `FolderPagedView` for paging through items
- A `FolderNameEditText` for editing the folder name
- Page indicators for multi-page folders
- Drag-and-drop support for reordering items within the folder

### 49.8.5 FolderPagedView

`FolderPagedView` extends `PagedView` to display folder contents in a grid:

```java
// src/com/android/launcher3/folder/FolderPagedView.java
public class FolderPagedView extends PagedView<PageIndicatorDots>
        implements ClipPathView {

    private static final int REORDER_ANIMATION_DURATION = 230;
    private static final int START_VIEW_REORDER_DELAY = 30;
    private static final float VIEW_REORDER_DELAY_FACTOR = 0.9f;

    private final FolderGridOrganizer mOrganizer;
    private int mGridCountX;
    private int mGridCountY;
```

Each page in the folder is a `CellLayout` with the folder's grid dimensions
(typically 3x4 or 4x4 depending on the device profile).

### 49.8.6 FolderGridOrganizer

`FolderGridOrganizer` manages item positions based on rank:

```java
// src/com/android/launcher3/folder/FolderGridOrganizer.java
public class FolderGridOrganizer {
    private final int mMaxCountX;
    private final int mMaxCountY;
    private final int mMaxItemsPerPage;
    private int mNumItemsInFolder;
    private int mCountX;
    private int mCountY;

    public static FolderGridOrganizer createFolderGridOrganizer(DeviceProfile profile) {
        return new FolderGridOrganizer(
                profile.getFolderProfile().getNumColumns(),
                profile.getFolderProfile().getNumRows()
        );
    }
```

The organizer dynamically adjusts the grid size based on content count. The grid
grows as roughly `countX = ceil(sqrt(count))` with `countY <= countX` (1 item:
1x1, 2 items: 2x1, 3-4 items: 2x2, and so on). The full
`mMaxCountX x mMaxCountY` grid is used only once the item count reaches
`mMaxItemsPerPage`.

### 49.8.7 Auto-Organize and Folder Naming

When items are dragged together to create a folder, the system automatically
suggests a folder name using `FolderNameProvider`:

```java
// src/com/android/launcher3/folder/FolderNameProvider.java
public class FolderNameProvider {
    public static final int SUGGEST_MAX = 4;

    @Inject
    public FolderNameProvider() {
        Preconditions.assertWorkerThread();
    }
```

The naming algorithm examines the apps in the folder and attempts to find a
common category. It uses information from the model and can provide up to 4
name suggestions. The `FolderNameSuggestionLoader` coordinates loading suggestions
asynchronously:

```kotlin
// src/com/android/launcher3/folder/FolderNameSuggestionLoader.kt
```

### 49.8.8 Folder Open/Close Animation

The folder open animation is managed by `FolderAnimationManager`:

```java
// src/com/android/launcher3/folder/FolderAnimationManager.java
```

The animation includes:

1. **Preview-to-folder** -- the small preview icons scale up to the full folder
2. **Background reveal** -- the folder background circle expands
3. **Content fade-in** -- folder items fade in with a stagger
4. **Scrim darkening** -- the background dims behind the folder

Spring animations (`FolderSpringAnimatorSet`) provide a bouncy, natural feel:

```kotlin
// src/com/android/launcher3/folder/FolderSpringAnimatorSet.kt
```

The close animation reverses these steps. `FolderOpenCloseAnimationListener`
handles callbacks for animation lifecycle events.

### 49.8.9 Folder Creation via Drag

When the user drags one icon over another on the workspace, a folder is created.

#### Folder Creation Sequence

```mermaid
sequenceDiagram
    participant User
    participant WS as Workspace
    participant CL as CellLayout
    participant L as Launcher
    participant MW as ModelWriter
    participant FI as FolderIcon

    User->>WS: Drag icon A over icon B
    WS->>CL: Detect overlap
    CL->>WS: Report merge candidate
    WS->>L: createFolder(itemA, itemB, cell)
    L->>MW: addToFolder(folderInfo)
    MW->>MW: Write to database
    L->>FI: Create FolderIcon
    FI->>FI: Animate preview
    WS->>WS: Replace icons with FolderIcon
```

---

## 49.9 Theming

### 49.9.1 ThemeManager

The `ThemeManager` is a Dagger singleton that centralizes icon theming:

```kotlin
// src/com/android/launcher3/graphics/ThemeManager.kt
@LauncherAppSingleton
class ThemeManager
@Inject
constructor(
    @ApplicationContext private val context: Context,
    private val prefs: LauncherPrefs,
    private val themePreference: ThemePreference,
    @Named(ICON_FACTORY_DAGGER_KEY)
    private val iconThemeFactories: Map<String, IconThemeFactory>,
    @Ui mainExecutor: LooperExecutor,
    overlayChangeHandler: OverlayChangeHandler,
    lifecycle: DaggerSingletonTracker,
) {
    private val _iconShapeData = MutableListenableRef(IconShape.EMPTY)
    val iconShapeData: ListenableRef<IconShape> = _iconShapeData.asListenable()
    var iconState = parseIconState(null)
```

The `ThemeManager` manages:

- **Icon shape** -- the adaptive icon mask shape (circle, squircle, etc.)
- **Icon theme** -- monochrome/themed icon rendering
- **Folder shape** -- the shape used for folder backgrounds
- **Theme controller** -- coordinates icon recoloring

### 49.9.2 Dynamic Color (Material You)

Launcher3 integrates with Android's Material You dynamic color system. The color
pipeline extracts colors from the wallpaper and applies them throughout the UI.

`WallpaperThemeManager` is initialized in `Launcher.onCreate()`:

```java
// src/com/android/launcher3/Launcher.java
mWallpaperThemeManager = new WallpaperThemeManager(this);
```

The wallpaper colors flow through the system:

```mermaid
graph LR
    WP[Wallpaper] -->|color extraction| WCE[WallpaperColors]
    WCE -->|to system| DCS[Dynamic Color Scheme]
    DCS -->|themed attrs| LA[Launcher Activity]
    LA -->|apply| WS[Workspace Scrim]
    LA -->|apply| AA[AllApps Background]
    LA -->|apply| TB[Taskbar Background]
    DCS -->|icon tinting| IC[Icon Cache]
    IC -->|mono icons| BTV[BubbleTextView]
```

### 49.9.3 Themed Icons

When themed icons are enabled, the `ThemeManager` applies monochrome icon
rendering:

```kotlin
// src/com/android/launcher3/graphics/ThemeManager.kt
@Deprecated("Use [ThemePreference] instead")
var isMonoThemeEnabled
    set(value) = themePreference.setValue(if (value) MONO_THEME_VALUE else null)
    get() = MONO_THEME_VALUE == themePreference.value
```

The themed icon pipeline:

1. Check if the app provides a monochrome icon in its `AdaptiveIconDrawable`
2. If available, extract the monochrome layer
3. Tint it with the wallpaper-derived palette color
4. Cache the themed version in the icon database

Apps that do not provide a monochrome layer receive a fallback treatment
(the full-color icon may be desaturated or overlaid).

### 49.9.4 Icon Shapes

Icon shapes are defined via `ShapeDelegate` and loaded from the system overlay:

```kotlin
// src/com/android/launcher3/graphics/ShapeDelegate.kt
```

The `ShapesProvider` loads available shapes:

```kotlin
// src/com/android/launcher3/shapes/ShapesProvider.kt
```

Supported shapes include circles, rounded squares, squircles, teardrops, and
custom SVG-based paths. The icon shape affects:

- App icon clipping
- Folder icon background
- Widget corner radius
- Notification dot positioning

### 49.9.5 Scrim and Background Treatment

Scrim views provide the visual background treatment:

```java
// src/com/android/launcher3/graphics/Scrim.java
// src/com/android/launcher3/graphics/SysUiScrim.java
```

`SysUiScrim` manages the gradient scrim over the system bars, while
the all-apps scrim provides the dark overlay when the drawer opens.

The `PillColorProvider` generates colors for rounded-pill UI elements:

```kotlin
// src/com/android/launcher3/PillColorProvider.kt
```

### 49.9.6 Wallpaper-Based Colors

The `LocalColorExtractor` extracts colors from the wallpaper behind each widget:

```java
// src/com/android/launcher3/widget/LocalColorExtractor.java
```

This allows widgets to adapt their appearance to the wallpaper region they
cover, providing a cohesive visual experience across the home screen.

### 49.9.7 Dark Mode Support

Launcher3 responds to system dark mode changes via `CONFIG_UI_MODE`:

```java
// src/com/android/launcher3/Launcher.java (imports)
import static android.content.pm.ActivityInfo.CONFIG_UI_MODE;
```

Dark mode affects:

- Workspace page indicators
- All-apps drawer background and text colors
- Folder backgrounds
- Widget background tinting
- Scrim colors and opacity
- Taskbar appearance

The `Themes` utility class provides helpers for reading themed attributes:

```java
// src/com/android/launcher3/util/Themes.java
```

---

## 49.10 Home Organizer and Workspace AppFunctions

### 49.10.1 Home Organizer ("Condo Planner")

Android 17 QPR2 introduces the Home Organizer subsystem ("Condo Planner") under
`src/com/android/launcher3/organizer/`. It lets users reorder or remove home
screen pages in an overview grid and generate themed workspace layouts.

`OrganizerActivity`
(`src/com/android/launcher3/organizer/ui/view/OrganizerActivity.kt:54-258`) hosts
a Jetpack Compose `NavHost` with Material Shared Axis X transitions
(`rememberSharedAxisXTransitions` in
`src/com/android/launcher3/organizer/ui/composable/SharedAxisTransitions.kt:70-80`).
It routes between five destinations:

- `MODE_WORKSPACE`: displays `WorkspaceOrganizer`
- `MODE_LOADING_CLASSIFICATION`: classifies apps for topic generation
- `MODE_SPACE`: displays `CreateScreen` for picking a space topic
- `MODE_LOADING_GENERATION`: generates candidate screen layouts
- `MODE_SPACE_CHOOSER`: displays `ChooseLayout` to preview and add a page

`WorkspaceOrganizer`
(`src/com/android/launcher3/organizer/ui/composable/WorkspaceOrganizer.kt:120-292`)
fades Launcher's `dragLayer` and `workspace` during entry and exit animations.
`WorkspacePreviewLoader`
(`src/com/android/launcher3/organizer/ui/view/WorkspacePreviewLoader.kt:30-59`)
captures each `CellLayout` page into a hardware `RenderNode` on the UI
coroutine context.

`OrganizerActivity` (`OrganizerActivity.kt:89,114`) drives window blur and dim
through `BlurController`
(`src/com/android/launcher3/organizer/ui/view/BlurController.kt:28-90`). Calling
`Window.setBackgroundBlurRadius()` on every animation frame triggers synchronous
120 Hz `ViewRootImpl.relayoutWindow` Binder IPCs and causes wallpaper flashes.
Instead, `BlurController` acquires a `BackgroundBlurDrawable` from
`decorView.viewRootImpl?.createBackgroundBlurDrawable()`.
It layers that drawable behind a dim drawable and updates blur radius and alpha
directly on VSYNC via `updateBlurAndDim(progress)`. Elsewhere in Launcher3,
`BlurBackgroundHelper.isHomescreenBlurFlagEnabled()`
(`src/com/android/launcher3/util/BlurBackgroundHelper.kt:73-74`) gates broader
home-screen blur behind `blur_on_more_surfaces`
(`aconfig/launcher.aconfig:404-408`, enabled in `cp3a`) and
`config_enableBlurExpansion`.

#### Home Organizer Flow and Signal Pipeline

```mermaid
flowchart LR
    WLP["WorkspaceLongPressOptions<br/>(condo_planner / just_overview)"] -->|starts| OA[OrganizerActivity]
    OA -->|"Shared Axis X NavHost"| WO[WorkspaceOrganizer]
    WO -->|"Flags.condoPlanner()"| CS[CreateScreen / ChooseLayout]
    WO -->|loadPagePreview| WPL["WorkspacePreviewLoader<br/>(RenderNode per CellLayout)"]
    WSP["WorkspaceSignalProvider<br/>(HomeScreenRepository)"] -->|"@IntoSet (GeneratorModule)"| USA["UserSignalAggregator<br/>(no production callers)"]
```

A separate signal-collection scaffold exists alongside the active
`SpaceCreatorViewModel` and `ScreenCreationSession` flow.
`WorkspaceSignalProvider`
(`src/com/android/launcher3/organizer/data/WorkspaceSignalProvider.kt:29-68`)
implements `UserSignalProvider`. On a background context, it reads
`HomeScreenRepository.workspaceState` and serializes grid size, screens, apps,
folders, and widget spans into a `UserSignal`. `GeneratorModule.kt:73`
multibinds `WorkspaceSignalProvider` via `@IntoSet` for `UserSignalAggregator`
(`src/com/android/launcher3/organizer/domain/interactor/UserSignalAggregator.kt:28-40`).
However, `UserSignalAggregator` has no production callers yet;
`SpaceCreatorViewModel`, `CreateScreen`, and `ChooseLayout` do not inject or
call it.

Two aconfig flags control the organizer's visibility in `aconfig/launcher.aconfig`:

- **`condo_planner`** (`aconfig/launcher.aconfig:558-563`): enables the full
  workspace overview and space-creation flows.
- **`condo_planner_just_overview`** (`aconfig/launcher.aconfig:946-951`):
  replaces the earlier `isolate_workspace_organizer` flag. It keeps the
  organizer entry in `WorkspaceLongPressOptions.kt:212`, while hiding the
  add-screen and space-creation controls in `WorkspaceOrganizer.kt:271,419`.

Both flags are enabled in `trunk_staging` and remain off by default in release
(`cp4a`) builds.

### 49.10.2 Workspace AppFunctions

Launcher3 exposes workspace query and mutation endpoints to AI agents through
`WorkspaceAppFunctions`
(`modules/appfunctions/src/com/android/launcher3/appfunctions/workspace/WorkspaceAppFunctions.kt:35-381`).
`LauncherApplication.getAppFunctionConfiguration()`
(`src/com/android/launcher3/LauncherApplication.java:76-84`) registers
`WorkspaceAppFunctions` only when `com.android.launcher3.condo_planner_functions`
(`aconfig/launcher.aconfig:565-570`) is enabled, which is off by default in
release builds.

Callers first invoke read-only queries (`getCurrentWorkspace`,
`getInstalledApps`, or `getInstalledWidgets`) to receive a `Proof` token. The
five mutation endpoints verify that token before altering state:

- `removeItem(params, workspaceProof)`
- `moveItem(params, workspaceProof)`
- `addItem(params, workspaceProof, installedAppsProof, installedWidgetsProof)`
- `createFolder(params, proofs)`
- `removeScreen(screenIndex, workspaceProof)`

Mutations route through `WorkspaceMutationManager`
(`WorkspaceMutationManager.kt:30-163`), which runs the matching validator
(`RemoveItemValidator`, `MoveItemValidator`, `AddItemValidator`,
`CreateFolderValidator`, or `RemoveScreenValidator`). It then executes a
`WorkspaceTransaction` from `WorkspaceTransactionFactory`
(`WorkspaceTransactionFactoryImpl`) and reloads the UI via `WorkspaceReloader`.
`executeMutation` (`WorkspaceMutationManager.kt:122-155`) returns a
`WorkspaceUpdateResult` (`WorkspaceFlatTypes.kt:246-254`) carrying the
`changes` string formatted by `WorkspaceDiff.diff(before, after)`
(`WorkspaceDiff.kt:19-26`). `ErrorCode.toAppFunctionException(...)`
(`WorkspaceFlatTypes.kt:280-290`) maps `ITEM_NOT_FOUND`, `SCREEN_NOT_FOUND`,
`LOCATION_OCCUPIED`, `INVALID_PARAMETERS`, and `PROVIDER_ERROR` directly to
`androidx.appfunctions.AppFunctionException` subclasses.

---

## 49.11 Home Screen Files and `OverlayHost`

### 49.11.1 Home Screen Files and `FileOperationServiceProxy`

On desktop builds, Launcher3 displays files from the home screen directory on
the workspace. Because public FileManager APIs are not yet available,
`FileOperationServiceProxy`
(`src/com/android/launcher3/homescreenfiles/FileOperationServiceProxy.kt:58-414`),
gated by `com.android.launcher3.enable_home_screen_files_file_operation_service_proxy`
(`aconfig/launcher.aconfig:810-815`), bridges copy and move requests to
`DocumentsUI`.

Before issuing `ContentProvider.call()` to
`com.android.documentsui.home_screen_file_operations`,
`FileOperationServiceProxy.isEnabled` (`FileOperationServiceProxy.kt:75-93`)
verifies that the resolved provider package holds
`Manifest.permission.MANAGE_DOCUMENTS`. It invokes `copyToHomeScreen` or
`moveOrCopyToHomeScreen` and tracks job completion through a `Messenger`
callback.

On the `DocumentsUI` side, `HomeScreenFileOperationProvider`
(`packages/apps/DocumentsUI/src/com/android/documentsui/provider/HomeScreenFileOperationProvider.kt:83-167`)
is gated by
`com.android.documentsui.flags.homescreen_file_operations_contentprovider` and
protected by the `signature|recents` permission
`com.android.documentsui.HOME_SCREEN_FILE_OPERATIONS`
(`packages/apps/DocumentsUI/AndroidManifest.xml:58-61,293-299`). It checks
`finalDestination` so directories cannot move or copy into themselves, then
enqueues `FileOperationService` jobs.

#### Home Screen Files Copy and Move Bridge

```mermaid
sequenceDiagram
    participant L3 as FileOperationServiceProxy
    participant PM as PackageManager
    participant HSF as HomeScreenFile<br/>OperationProvider
    participant FOS as FileOperationService

    L3->>PM: checkPermission(MANAGE_DOCUMENTS)
    PM-->>L3: PERMISSION_GRANTED
    L3->>HSF: call("moveOrCopyToHomeScreen", uris, finalDestination, callback)
    HSF->>HSF: hasInvalidOperation(uris, finalDestination)
    HSF->>FOS: enqueue file operation job
    FOS-->>HSF: ACTION_PROGRESS broadcast
    HSF-->>L3: Messenger CB_MSG_FINISH (createdUris / failedUris)
```

Android 17 QPR2 adds two companion enhancements in `homescreenfiles/`:

- **Custom file and folder icon shapes**: `HomeScreenFilesIconProviderImpl`
  (`src/com/android/launcher3/homescreenfiles/HomeScreenFilesIconProvider.kt:74-225`)
  parses `R.string.home_screen_files_folder_icon_path_data` into a custom
  `IconShape` for folders and wraps MIME-type icons in themed
  `AdaptiveIconDrawable` delegates.
- **Trashed-file cell restoration**: `ItemDeleteHandler.onDeleteCompleteForHomeScreenFile()`
  (`src/com/android/launcher3/dragndrop/ItemDeleteHandler.kt:180-225`) moves
  deleted files to trash and builds
  `HomeScreenFilesUpdate.Extras.builder().findSpaceStartingFrom(item)`. Selecting
  Undo invokes `restoreFromTrash(trashPath, extras)` to restore the file near
  its prior cell, while `HomeScreenFilesUpdateTask.kt:192-195` skips
  mid-session back-filling to preserve that cell.

### 49.11.2 The `OverlayHost` Contract

To decouple minus-one overlay management from `QuickstepLauncher`, Android 17
QPR2 introduces `OverlayHost`
(`quickstep/src/com/android/launcher3/overlay/OverlayHost.kt:30-110`).
`OverlayHost` extends `ActivityContext` and defines the view and transition
contract expected by the overlay library:

- `getLauncherRootViewGroup()` and `getOverlayTransitionView()` supply the
  parent `ViewGroup` for `StartingWindowView` and the sliding host view.
- `onOverlayScrollChanged(progress)` forwards swipe progress to the host
  workspace.
- `setLauncherOverlay(...)`, `recreateOverlay()`, and `isOverlayAllowed()`
  manage attachment and availability.

`LauncherOverlayHost`
(`quickstep/src/com/android/launcher3/overlay/LauncherOverlayHost.kt:29-57`)
implements `OverlayHost` for `QuickstepLauncher` using Kotlin interface
delegation (`ActivityContext by activity`). `BaseFragmentOverlayManager`
(`BaseFragmentOverlayManager.kt:33-144`) and `TaskFragmentOverlayManager`
(`TaskFragmentOverlayManager.kt:61-102`) consume `OverlayHost` to host the
minus-one activity inside a `TaskFragment`. They also monitor input via
`InputMonitorManager` and watch `OSEManager` and `AllAppsStore` for package or
suspension changes.

---

## 49.12 Try It: Customize the Launcher Grid

This section walks through modifying the Launcher3 grid configuration to create
a custom layout. We will change the default phone grid from 4x5 to 6x5 and adjust
icon sizes accordingly.

### 49.12.1 Understanding the Grid System

The grid is defined in two files:

1. **`res/xml/device_profiles.xml`** -- declares grid options with row/column counts
2. **`InvariantDeviceProfile.java`** -- parses and selects the appropriate grid

The XML defines grid options like this:

```xml
<!-- res/xml/device_profiles.xml -->
<grid-option
    launcher:name="4_by_4"
    launcher:numRows="4"
    launcher:numColumns="4"
    launcher:numFolderRows="3"
    launcher:numFolderColumns="4"
    launcher:numHotseatIcons="4"
    launcher:dbFile="launcher_4_by_4.db"
    launcher:defaultLayoutId="@xml/default_workspace_4x4"
    launcher:deviceCategory="phone|multi_display" >

    <display-option
        launcher:name="Short Stubby"
        launcher:minWidthDps="275"
        launcher:minHeightDps="420"
        launcher:iconImageSize="48"
        launcher:iconTextSize="13.0"
        launcher:allAppsBorderSpace="16"
        launcher:allAppsCellHeight="104"
        launcher:canBeDefault="true" />
```

### 49.12.2 Step 1: Add a New Grid Option

Add a new `grid-option` entry in `res/xml/device_profiles.xml`:

```xml
<grid-option
    launcher:name="6_by_5_custom"
    launcher:numRows="5"
    launcher:numColumns="6"
    launcher:numFolderRows="3"
    launcher:numFolderColumns="4"
    launcher:numHotseatIcons="6"
    launcher:dbFile="launcher_6_by_5_custom.db"
    launcher:defaultLayoutId="@xml/default_workspace_6x5"
    launcher:deviceCategory="phone" >

    <display-option
        launcher:name="Custom Dense Grid"
        launcher:minWidthDps="300"
        launcher:minHeightDps="500"
        launcher:iconImageSize="40"
        launcher:iconTextSize="11.0"
        launcher:allAppsBorderSpace="12"
        launcher:allAppsCellHeight="88"
        launcher:canBeDefault="true" />
</grid-option>
```

Key parameters:

- `numRows="5"` and `numColumns="6"` -- defines the 6x5 grid
- `iconImageSize="40"` -- smaller icons (48dp is the default)
- `iconTextSize="11.0"` -- smaller text to fit more columns
- `numHotseatIcons="6"` -- matches the column count
- `allAppsCellHeight="88"` -- compact cells for the all-apps drawer

### 49.12.3 Step 2: Create a Default Layout

Create `res/xml/default_workspace_6x5.xml` with the initial home screen content:

```xml
<?xml version="1.0" encoding="utf-8"?>
<favorites
    xmlns:launcher="http://schemas.android.com/apk/res-auto"
    xmlns:android="http://schemas.android.com/apk/res/android">

    <!-- First row: favorite apps -->
    <favorite
        launcher:packageName="com.android.dialer"
        launcher:className="com.android.dialer.main.impl.MainActivity"
        launcher:container="-101"
        launcher:screen="0"
        launcher:x="0"
        launcher:y="0" />

    <favorite
        launcher:packageName="com.android.contacts"
        launcher:className="com.android.contacts.activities.PeopleActivity"
        launcher:container="-101"
        launcher:screen="0"
        launcher:x="1"
        launcher:y="0" />

    <!-- Hotseat items -->
    <favorite
        launcher:packageName="com.android.messaging"
        launcher:className="com.android.messaging.ui.conversationlist.ConversationListActivity"
        launcher:container="-101"
        launcher:screen="0"
        launcher:x="2"
        launcher:y="0" />
</favorites>
```

### 49.12.4 Step 3: Update Grid Selection Logic

In `InvariantDeviceProfile.java`, the grid selection uses the `GRID_NAME` preference.
To force your custom grid during development, temporarily modify the initialization:

The relevant file is:
```
src/com/android/launcher3/InvariantDeviceProfile.java
```

The IDP reads the grid preference with:

```java
// InvariantDeviceProfile initialization
LauncherPrefs prefs = ...;
String gridName = prefs.get(GRID_NAME);
```

You can set the grid name to `"6_by_5_custom"` via the launcher settings UI
or by writing the preference directly in a debug build:

```java
// In a test or debug setup:
LauncherPrefs.getPrefs(context)
    .edit()
    .putString("idp_grid_name", "6_by_5_custom")
    .apply();
```

### 49.12.5 Step 4: Adjust Responsive Specs

For the denser grid, create or modify responsive spec XML files. The workspace
cell spec controls how much space each cell gets:

Create `res/xml/spec_workspace_6_by_5_custom.xml`. Follow the schema of the
real spec files (e.g. `res/xml/spec_handheld_workspace_cell_3_row.xml`). The file
has a `<cellSpecs>` root with `<specs>` groups keyed by aspect ratio. Each group
has `<cellSpec>` entries whose children set the individual dimensions:

```xml
<?xml version="1.0" encoding="utf-8"?>
<cellSpecs xmlns:launcher="http://schemas.android.com/apk/res-auto">
    <specs launcher:maxAspectRatio="@dimen/aspect_ratio_portrait">
        <cellSpec
            launcher:dimensionType="height"
            launcher:maxAvailableSize="9999dp">
            <iconSize launcher:fixedSize="40dp" />
            <iconTextSize launcher:fixedSize="11sp" />
            <iconDrawablePadding launcher:fixedSize="4dp" />
        </cellSpec>
    </specs>
    <specs launcher:maxAspectRatio="@dimen/aspect_ratio_landscape">
        <cellSpec
            launcher:dimensionType="height"
            launcher:maxAvailableSize="9999dp">
            <iconSize launcher:fixedSize="44dp" />
            <iconTextSize launcher:fixedSize="12sp" />
            <iconDrawablePadding launcher:fixedSize="5dp" />
        </cellSpec>
    </specs>
</cellSpecs>
```

### 49.12.6 Step 5: Build and Test

Build the modified launcher:

```bash
# From AOSP root
source build/envsetup.sh
lunch <target>
m Launcher3
```

To test on an emulator, push the APK:

```bash
adb install -r out/target/product/<device>/system/priv-app/Launcher3/Launcher3.apk
adb shell am force-stop com.android.launcher3
```

### 49.12.7 Step 6: Verify Grid Metrics

Launch the Settings app on the device, navigate to the Launcher settings, and
select the custom grid. Alternatively, use the customization surface:

1. Long-press on the home screen to enter Edit Mode
2. The workspace should show the 6-column grid
3. Verify that icons are smaller but still readable
4. Check that the hotseat shows 6 slots
5. Open a folder and verify the 4x3 folder grid

### 49.12.8 Understanding the Grid Calculation

When a grid option is selected, `InvariantDeviceProfile` computes the device
profile through interpolation between defined display options:

```java
// InvariantDeviceProfile.java
private static final float KNEARESTNEIGHBOR = 3;
private static final float WEIGHT_POWER = 5;
private static final float WEIGHT_EFFICIENT = 100000f;
```

The algorithm:

1. Find the `K` nearest display options (by screen dimension distance)
2. Weight each option inversely proportional to distance raised to `WEIGHT_POWER`
3. Interpolate icon size, text size, and spacing between the options

This ensures smooth scaling across different screen sizes within a grid option.

### 49.12.9 Advanced: Adding a Two-Panel Grid

For foldable devices, you can define a two-panel grid option with separate
portrait and landscape configurations. There are four size indices, defined in
`DeviceTypedMap` (`InvariantDeviceProfile.java` only imports them):

```kotlin
// src/com/android/launcher3/deviceprofile/parser/DeviceTypedMap.kt
const val INDEX_DEFAULT: Int = 0             // Portrait
const val INDEX_LANDSCAPE: Int = 1           // Landscape
const val INDEX_TWO_PANEL_PORTRAIT: Int = 2  // Two-panel portrait
const val INDEX_TWO_PANEL_LANDSCAPE: Int = 3 // Two-panel landscape
```

Border spaces, cell heights, and other dimensions can be specified independently
for each index. This gives fine-grained control over the layout in each
configuration.

### 49.12.10 Key Files Reference

For the grid customization exercise, these are the essential files:

| File | Purpose |
|---|---|
| `res/xml/device_profiles.xml` | Grid option definitions |
| `src/.../InvariantDeviceProfile.java` | Grid selection and interpolation |
| `src/.../DeviceProfile.kt` | Runtime layout computation |
| `src/.../CellLayout.java` | Grid cell rendering |
| `src/.../Workspace.java` | Page-level grid management |
| `src/.../Hotseat.java` | Bottom row grid |
| `res/xml/default_workspace_*.xml` | Default workspace layouts |
| `src/.../responsive/*.kt` | Responsive spec system |

---

## Summary

This chapter has explored the Launcher3 codebase in AOSP, covering:

- **Architecture** (Section 49.1): The model-view separation between `LauncherModel`
  (data loading on `MODEL_EXECUTOR`) and the view hierarchy rooted at `Launcher`.
  The `StateManager` drives animated transitions between states like NORMAL,
  ALL_APPS, SPRING_LOADED, and OVERVIEW. Dagger dependency injection manages the
  singleton graph.

- **App Icons and Grid** (Section 49.2): The `ItemInfo` hierarchy represents all
  launcher items. `CellLayout` provides the grid container, and `BubbleTextView`
  renders icons. `DeviceProfile` and `InvariantDeviceProfile` adapt layouts via
  XML grids and responsive specs, alongside `HorizontalPagerDotsView` and
  per-widget swipe hardware layers.

- **Widget System** (Section 49.3): `LauncherWidgetHolder` and
  `WidgetHostProvider` wrap `ListenableAppWidgetHost` for lifecycle-aware widget
  management. The widget picker is a standalone Jetpack Compose activity
  (`WidgetPickerActivity` and modular `modules/widgetpicker/` targets), backed by
  `WidgetPickerDataProvider` and `WidgetPickerData`. The pinning flow runs picked
  widgets through `PendingItemDragHelper`, binding, configuration, and resize.

- **Drag and Drop** (Section 49.4): `DragController` manages the drag lifecycle
  with `DragView` as the visual feedback and `DragLayer` as the intercept layer.
  `SpringLoadedDragController` handles delayed page switching. Drop targets
  include `Workspace`, `Folder`, `Hotseat`, and `DeleteDropTarget`.

- **Recents Integration** (Section 49.5): `QuickstepLauncher` extends `Launcher`
  to serve as the recents provider, with `RecentsSurfaceManager` supporting
  surface-hosted overview. `OverviewCommandHelper` processes commands,
  `RecentsView` displays task cards, and `TaskView` pairs `TaskContentView` with
  `TaskHeaderView` or Compose `TaskHeader`. Gesture navigation flows through
  `TouchInteractionService`.

- **Taskbar** (Section 49.6): `TaskbarActivityContext` manages a per-display
  taskbar via `TaskbarManager` and `DisplayModel`. Controllers cover stashing,
  drag-and-drop, desktop mode, `TaskbarInteractionPolicyController`,
  `TaskbarRecentAppsIconCache`, the Remote Apps button, and `CueBarController`
  backed by `cuebarlib`.

- **Search Integration** (Section 49.7): `AllAppsSearchBarController` dispatches
  queries to `SearchAlgorithm` implementations. `DefaultAppSearchAlgorithm`
  performs title matching on the model thread. External providers can replace
  the search implementation.

- **Folder System** (Section 49.8): `FolderIcon` represents folders on the
  workspace with a 4-item preview. `Folder` is the expanded view containing
  `FolderPagedView` for paged content. `FolderNameProvider` suggests names
  based on app categories. Spring animations provide natural folder open/close
  transitions.

- **Theming** (Section 49.9): `ThemeManager` centralizes icon shape and theme
  management. Material You integration extracts wallpaper colors for dynamic
  theming. Themed icons use monochrome layers tinted with the palette.
  `LocalColorExtractor` adapts widget backgrounds to the wallpaper.

- **Home Organizer and Workspace AppFunctions** (Section 49.10): `OrganizerActivity`
  and `WorkspaceOrganizer` manage page previews (`WorkspacePreviewLoader`) and
  space creation (`WorkspaceSignalProvider`). `WorkspaceAppFunctions` exposes
  validated query and mutation endpoints to agents.

- **Home Screen Files and `OverlayHost`** (Section 49.11):
  `FileOperationServiceProxy` bridges desktop file copy and move requests to
  `DocumentsUI`'s `HomeScreenFileOperationProvider`. `OverlayHost` and
  `LauncherOverlayHost` decouple minus-one `TaskFragment` overlay managers from
  `QuickstepLauncher`.

- **Grid Customization** (Section 49.12): A hands-on exercise for adding a custom
  6x5 grid by modifying `device_profiles.xml`, creating default layouts, and
  adjusting responsive specs.

### Key Source Paths

All paths relative to `packages/apps/Launcher3/` unless prefixed otherwise:

| Component | Path |
|---|---|
| Launcher activity | `src/com/android/launcher3/Launcher.java` |
| Workspace | `src/com/android/launcher3/Workspace.java` |
| CellLayout | `src/com/android/launcher3/CellLayout.java` |
| BubbleTextView | `src/com/android/launcher3/BubbleTextView.java` |
| Hotseat | `src/com/android/launcher3/Hotseat.java` |
| LauncherModel | `src/com/android/launcher3/LauncherModel.kt` |
| HomeScreenRepository | `src/com/android/launcher3/model/repository/HomeScreenRepository.kt` |
| RestoreStateManager | `src/com/android/launcher3/provider/RestoreStateManager.kt` |
| StateManagerProtoLogProxy | `protolog/src/com/android/launcher3/util/StateManagerProtoLogProxy.java` |
| RecentsSurfaceProtoLogProxy | `protolog/src/com/android/quickstep/util/RecentsSurfaceProtoLogProxy.java` |
| AppLockShortcut | `src/com/android/launcher3/popup/AppLockShortcut.kt` |
| SearchRoleApi | `src/com/android/launcher3/qsb/SearchRoleApi.kt` |
| BlurController | `src/com/android/launcher3/organizer/ui/view/BlurController.kt` |
| TaskViewDragController | `quickstep/src/com/android/quickstep/dragdrop/TaskViewDragController.kt` |
| TaskbarUi annotation | `modules/concurrent/src/com/android/launcher3/concurrent/annotations/TaskbarUi.kt` |
| TaskbarTransitionProvider | `quickstep/src/com/android/launcher3/taskbar/TaskbarTransitionProvider.kt` |
| TaskbarIconContainersCoordinator | `quickstep/src/com/android/launcher3/taskbar/customization/TaskbarIconContainersCoordinator.kt` |
| LauncherAppState | `src/com/android/launcher3/LauncherAppState.kt` |
| InvariantDeviceProfile | `src/com/android/launcher3/InvariantDeviceProfile.java` |
| DeviceProfile | `src/com/android/launcher3/DeviceProfile.kt` |
| HorizontalPagerDotsView | `src/com/android/launcher3/pageindicators/HorizontalPagerDotsView.kt` |
| LauncherState | `src/com/android/launcher3/LauncherState.java` |
| StateManager | `src/com/android/launcher3/statemanager/StateManager.java` |
| DragController | `src/com/android/launcher3/dragndrop/DragController.java` |
| DragLayer | `src/com/android/launcher3/dragndrop/DragLayer.java` |
| DragView | `src/com/android/launcher3/dragndrop/DragView.java` |
| SpringLoadedDragController | `src/com/android/launcher3/dragndrop/SpringLoadedDragController.kt` |
| FolderIcon | `src/com/android/launcher3/folder/FolderIcon.java` |
| Folder | `src/com/android/launcher3/folder/Folder.java` |
| FolderPagedView | `src/com/android/launcher3/folder/FolderPagedView.java` |
| FolderGridOrganizer | `src/com/android/launcher3/folder/FolderGridOrganizer.java` |
| FolderNameProvider | `src/com/android/launcher3/folder/FolderNameProvider.java` |
| LauncherWidgetHolder | `src/com/android/launcher3/widget/LauncherWidgetHolder.kt` |
| ListenableAppWidgetHost | `src/com/android/launcher3/widget/ListenableAppWidgetHost.kt` |
| WidgetHostProvider | `src/com/android/launcher3/widget/WidgetHostProvider.kt` |
| WidgetPickerActivity | `src/com/android/launcher3/widgetpicker/WidgetPickerActivity.kt` |
| WidgetPickerComposeWrapper | `src/com/android/launcher3/widgetpicker/WidgetPickerComposeWrapper.kt` |
| QuickstepWidgetPickerActivity | `quickstep/src/com/android/launcher3/QuickstepWidgetPickerActivity.kt` |
| Widget catalogs (Compose) | `modules/widgetpicker/ui/src/com/android/launcher3/widgetpicker/ui/` |
| WidgetPreview (Compose) | `modules/widgetpicker/ui_components/src/com/android/launcher3/widgetpicker/ui/components/WidgetPreview.kt` |
| WidgetPickerEventListeners | `modules/widgetpicker/event_listeners/src/com/android/launcher3/widgetpicker/event_listeners/WidgetPickerEventListeners.kt` |
| WidgetPickerDataProvider | `src/com/android/launcher3/widget/picker/model/WidgetPickerDataProvider.kt` |
| ThemeManager | `src/com/android/launcher3/graphics/ThemeManager.kt` |
| AllAppsContainer | `src/com/android/launcher3/allapps/ActivityAllAppsContainerView.java` |
| AlphabeticalAppsList | `src/com/android/launcher3/allapps/AlphabeticalAppsList.java` |
| SearchBarController | `src/com/android/launcher3/allapps/search/AllAppsSearchBarController.java` |
| DefaultSearch | `src/com/android/launcher3/allapps/search/DefaultAppSearchAlgorithm.java` |
| ItemInfo | `src/com/android/launcher3/model/data/ItemInfo.java` |
| WorkspaceItemInfo | `src/com/android/launcher3/model/data/WorkspaceItemInfo.java` |
| Grid profiles | `res/xml/device_profiles.xml` |
| OrganizerActivity | `src/com/android/launcher3/organizer/ui/view/OrganizerActivity.kt` |
| WorkspacePreviewLoader | `src/com/android/launcher3/organizer/ui/view/WorkspacePreviewLoader.kt` |
| WorkspaceSignalProvider | `src/com/android/launcher3/organizer/data/WorkspaceSignalProvider.kt` |
| WorkspaceAppFunctions | `modules/appfunctions/src/com/android/launcher3/appfunctions/workspace/WorkspaceAppFunctions.kt` |
| FileOperationServiceProxy | `src/com/android/launcher3/homescreenfiles/FileOperationServiceProxy.kt` |
| HomeScreenFileOperationProvider | `packages/apps/DocumentsUI/src/com/android/documentsui/provider/HomeScreenFileOperationProvider.kt` |
| OverlayHost | `quickstep/src/com/android/launcher3/overlay/OverlayHost.kt` |
| LauncherOverlayHost | `quickstep/src/com/android/launcher3/overlay/LauncherOverlayHost.kt` |
| QuickstepLauncher | `quickstep/src/com/android/launcher3/uioverrides/QuickstepLauncher.java` |
| RecentsView | `quickstep/src/com/android/quickstep/views/RecentsView.java` |
| TaskView | `quickstep/src/com/android/quickstep/views/TaskView.kt` |
| TaskHeaderView | `quickstep/src/com/android/quickstep/views/TaskHeaderView.kt` |
| TaskHeader (Compose) | `quickstep/src/com/android/quickstep/views/composable/TaskHeader.kt` |
| OverviewCommandHelper | `quickstep/src/com/android/quickstep/OverviewCommandHelper.kt` |
| TaskbarActivityContext | `quickstep/src/com/android/launcher3/taskbar/TaskbarActivityContext.java` |
| StashedHandleVC | `quickstep/src/com/android/launcher3/taskbar/StashedHandleViewController.java` |
| TaskbarManager (interface) | `quickstep/src/com/android/launcher3/taskbar/TaskbarManager.kt` |
| TaskbarManagerImpl | `quickstep/src/com/android/launcher3/taskbar/TaskbarManagerImpl.java` |
| PerDisplayTaskbarResource | `quickstep/src/com/android/launcher3/taskbar/PerDisplayTaskbarResource.kt` |
| TaskbarDesktopModeController | `quickstep/src/com/android/launcher3/taskbar/TaskbarDesktopModeController.kt` |
| TaskbarInteractionPolicyController | `quickstep/src/com/android/launcher3/taskbar/TaskbarInteractionPolicyController.kt` |
| TaskbarRecentAppsIconCache | `quickstep/src/com/android/launcher3/taskbar/TaskbarRecentAppsIconCache.kt` |
| TaskbarRemoteAppsController | `quickstep/src/com/android/launcher3/taskbar/remoteapps/TaskbarRemoteAppsController.kt` |
| CueBarController | `quickstep/src/com/android/launcher3/taskbar/CueBarController.kt` |
| Cue Bar shared library | `frameworks/libs/systemui/cuebarlib/` |
| DisplayModel | `quickstep/src/com/android/quickstep/DisplayModel.kt` |
| RecentsSurfaceManager | `quickstep/src/com/android/quickstep/window/RecentsSurfaceManager.kt` |
| RecentsSurfaceFlags | `quickstep/src/com/android/quickstep/window/RecentsSurfaceFlags.kt` |
| DesktopAppLaunchTransitionManager | `quickstep/src/com/android/launcher3/desktop/DesktopAppLaunchTransitionManager.kt` |
| DesktopRecentsTransitionController | `quickstep/src/com/android/launcher3/desktop/DesktopRecentsTransitionController.kt` |
| SearchUiManagerService (Ch. 51) | `frameworks/base/services/searchui/java/com/android/server/searchui/SearchUiManagerService.java` |
| SmartspaceManagerService (Ch. 51) | `frameworks/base/services/smartspace/java/com/android/server/smartspace/SmartspaceManagerService.java` |
