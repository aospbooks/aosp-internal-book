# Chapter 24: Display System

The Android display system spans three major processes: `system_server`,
`surfaceflinger`, and client applications. It also bridges two
languages (Java in the framework, C++ in the native compositor). Its
responsibilities include discovering physical panels and scheduling frame
refresh at precise VSYNC intervals. They also include compositing hundreds of
graphical layers into a single output image. This chapter examines every major
subsystem. The topics are:

- The Java-side `DisplayManagerService` that owns display lifecycle.
- The `DisplayArea` hierarchy that organizes window Z-ordering.
- The VSYNC pipeline from hardware interrupts through `Choreographer`.
- Screen rotation and foldable display management.
- Display cutout and rounded-corner handling.
- The SurfaceFlinger front-end refactor and `CompositionEngine`.
- Buffer management through `BLASTBufferQueue`.
- Virtual displays and mirroring.
- Color management.
- Display power control.

This chapter extends the foundations from the graphics rendering pipeline
(Chapter 13) and the system_server architecture (Chapter 20) into the
display-specific domain.

---

## 24.1 Display System Architecture

### 24.1.1 The Three-Layer Model

Android's display subsystem has three distinct layers. Each layer runs
in a different process and address space:

```mermaid
graph TB
    subgraph "Application Process"
        VRI["ViewRootImpl"]
        CH["Choreographer"]
        BBQ["BLASTBufferQueue"]
    end

    subgraph "system_server"
        DMS["DisplayManagerService"]
        WMS["WindowManagerService"]
        DPC["DisplayPowerController"]
        CDS["ColorDisplayService"]
        DSMS["DeviceStateManagerService"]
    end

    subgraph "surfaceflinger"
        SCH["Scheduler"]
        FE["FrontEnd<br/>(LayerLifecycleManager)"]
        CE["CompositionEngine"]
        HWC["HWComposer (HAL)"]
    end

    subgraph "Kernel / Hardware"
        DRM["DRM/KMS"]
        PANEL["Display Panel"]
    end

    VRI -->|"relayout/setFrame"| WMS
    CH -->|"VSYNC callback"| VRI
    BBQ -->|"SurfaceControl.Transaction"| FE
    DMS -->|"DisplayAdapter events"| WMS
    DMS -->|"DisplayPowerRequest"| DPC
    DMS <-->|"device state changes"| DSMS
    WMS -->|"layer state"| FE
    SCH -->|"VSYNC"| CE
    FE -->|"LayerSnapshots"| CE
    CE -->|"HWC calls"| HWC
    HWC -->|"DRM ioctl"| DRM
    DRM -->|"scanout"| PANEL
```

**Layer 1 -- Framework (system_server).** `DisplayManagerService` owns the
lifecycle of every display. It discovers physical displays through
`DisplayAdapter` implementations. It creates `LogicalDisplay` objects that map
to physical `DisplayDevice` instances. It also notifies `WindowManagerService`
of display additions, removals, and configuration changes.

**Layer 2 -- Native compositor (surfaceflinger).** SurfaceFlinger receives
buffer updates through `SurfaceControl.Transaction` and schedules composition
on VSYNC. It delegates the actual pixel blending to either the Hardware
Composer HAL (overlay planes) or the GPU (client composition via
RenderEngine).

**Layer 3 -- Kernel (DRM/KMS).** The Linux DRM subsystem manages display
hardware: mode setting, CRTC/encoder/connector topology, and page-flip
ioctls that trigger scanout of composed framebuffers.

### 24.1.2 DisplayManagerService

`DisplayManagerService` (DMS) is a `SystemService` registered during
`system_server` boot. It is one of the largest services in the framework.
Its Javadoc explains the architecture:

> The DisplayManagerService manages the global lifecycle of displays,
> decides how to configure logical displays based on the physical display
> devices currently attached, sends notifications to the system and to
> applications when the state changes.

DMS uses the `DisplayThread` (a shared `HandlerThread` running at
`THREAD_PRIORITY_DISPLAY + 1`) for its main handler. A single `SyncRoot` lock
protects all internal state. All display adapters and logical display objects
use the same lock:

```java
// frameworks/base/services/core/java/com/android/server/display/DisplayManagerService.java
private final SyncRoot mSyncRoot = new SyncRoot();
```

The lock ordering constraint is critical. DMS may hold `mSyncRoot` and call
into SurfaceFlinger (via `SurfaceControl`). But DMS must never call into
`WindowManagerService` while it holds `mSyncRoot`, because WMS holds its own
`mGlobalLock` and may call back into DMS. All potentially reentrant
out-calls are dispatched asynchronously through the handler.

### 24.1.3 Display Adapter Architecture

DMS discovers displays through a set of `DisplayAdapter` implementations:

```mermaid
classDiagram
    class DisplayAdapter {
        <<abstract>>
        +registerLocked()
        +Listener onDisplayDeviceEvent()
    }

    class LocalDisplayAdapter {
        -mDevices: LongSparseArray
        +onHotplug()
    }

    class VirtualDisplayAdapter {
        -mVirtualDisplayDevices: ArrayMap
        +createVirtualDisplayLocked()
    }

    class WifiDisplayAdapter {
        -mDisplayController: WifiDisplayController
        +requestConnectLocked()
    }

    class OverlayDisplayAdapter {
        -mOverlays: ArrayList
        +updateOverlayDisplayDevicesLocked()
    }

    DisplayAdapter <|-- LocalDisplayAdapter
    DisplayAdapter <|-- VirtualDisplayAdapter
    DisplayAdapter <|-- WifiDisplayAdapter
    DisplayAdapter <|-- OverlayDisplayAdapter

    class DisplayDeviceRepository {
        -mDisplayDevices: List
        +onDisplayDeviceEvent()
        +Listener interface
    }

    DisplayAdapter --> DisplayDeviceRepository : reports events
```

- **LocalDisplayAdapter** handles physical displays (built-in and external)
  reported by SurfaceFlinger's hotplug mechanism. Its display-event
  listener receives an `onHotplug()` callback. Then the adapter creates or
  removes `LocalDisplayDevice` instances backed by a SurfaceFlinger display
  token. It emits `DISPLAY_DEVICE_EVENT_ADDED`, `DISPLAY_DEVICE_EVENT_CHANGED`,
  and `DISPLAY_DEVICE_EVENT_REMOVED` notifications to
  `DisplayDeviceRepository` via `sendDisplayDeviceEventLocked()`.

- **VirtualDisplayAdapter** creates virtual displays on behalf of
  applications, receiving a `VirtualDisplayConfig` with dimensions, density,
  flags, and an `IVirtualDisplayCallback` for lifecycle management.

- **WifiDisplayAdapter** manages Miracast (Wi-Fi Display / WFD)
  connections via `WifiDisplayController`.

- **OverlayDisplayAdapter** creates developer overlay displays parsed from
  the `Settings.Global.OVERLAY_DISPLAY_DEVICES` setting (`overlay_display_devices`).

All adapters report to `DisplayDeviceRepository`, which maintains the
canonical list of active `DisplayDevice` objects and notifies DMS of changes.

### 24.1.4 LogicalDisplay and Physical Mapping

The separation between `LogicalDisplay` and `DisplayDevice` is fundamental.
A `LogicalDisplay` represents a display as seen by the rest of the system
(window manager, applications). A `DisplayDevice` represents the underlying
physical or virtual hardware.

```mermaid
classDiagram
    class LogicalDisplay {
        -mDisplayId: int
        -mLayerStack: int
        -mPrimaryDisplayDevice: DisplayDevice
        -mOverrideDisplayInfo: DisplayInfo
        -mDesiredDisplayModeSpecs
        -mIsEnabled: boolean
        -mIsInTransition: boolean
        +getDisplayInfoLocked()
        +configureDisplayLocked()
        +setDisplayInfoOverrideFromWindowManagerLocked()
    }

    class DisplayDevice {
        <<abstract>>
        -mDisplayAdapter: DisplayAdapter
        -mDisplayToken: IBinder
        -mUniqueId: String
        -mCurrentLayerStack: int
        +getDisplayDeviceInfoLocked()
        +configureSurfaceLocked()
        +getDisplaySurfaceDefaultSizeLocked()
    }

    class DisplayDeviceInfo {
        +width: int
        +height: int
        +densityDpi: int
        +xDpi: float
        +yDpi: float
        +renderFrameRate: float
        +supportedModes: Display.Mode[]
        +type: int
        +flags: int
    }

    LogicalDisplay "1" --> "1" DisplayDevice : mPrimaryDisplayDevice
    DisplayDevice --> DisplayDeviceInfo : getDisplayDeviceInfoLocked()
```

The key design insight, stated in the `LogicalDisplay` Javadoc:

> Logical displays and display devices are orthogonal concepts. Some mapping
> will exist between logical displays and display devices but it can be
> many-to-many and some might have no relation at all.

In practice, for single-display phones the mapping is 1:1. For foldables,
the mapping becomes dynamic. A single logical display (the default display,
ID 0) can be swapped between the inner and outer physical display devices
during fold/unfold transitions. `LogicalDisplayMapper` manages this swapping.

### 24.1.5 Display Configuration Flow

When a display is first connected, the configuration flows through multiple
components:

```mermaid
sequenceDiagram
    participant HW as Hardware / SurfaceFlinger
    participant LDA as LocalDisplayAdapter
    participant DDR as DisplayDeviceRepository
    participant LDM as LogicalDisplayMapper
    participant DMS as DisplayManagerService
    participant WMS as WindowManagerService

    HW->>LDA: Hotplug callback (connected)
    LDA->>LDA: Create LocalDisplayDevice
    LDA->>DDR: sendDisplayDeviceEventLocked(device, ADDED)
    DDR->>LDM: onDisplayDeviceEventLocked(device, DISPLAY_DEVICE_EVENT_ADDED)
    LDM->>LDM: Create LogicalDisplay with assigned displayId
    LDM->>DMS: Listener.onLogicalDisplayEventLocked(ADDED)
    DMS->>DMS: sendDisplayEventLocked(EVENT_ADDED)
    DMS->>WMS: onDisplayAdded(displayId)
    WMS->>WMS: Create DisplayContent, build DisplayArea hierarchy
```

DMS maintains two critical data structures for event delivery:

```java
// All callback records indexed by calling process id
private final SparseArray<CallbackRecord> mCallbacks = new SparseArray<>();
// All callback records indexed by [uid][pid]
private final SparseArray<SparseArray<CallbackRecord>> mCallbackRecordByPidByUid =
        new SparseArray<>();
```

Events are delivered via `MSG_DELIVER_DISPLAY_EVENT`, which is posted to the
handler. This makes delivery asynchronous, and it does not hold `mSyncRoot`.

### 24.1.6 Display Groups

Displays are grouped into `DisplayGroup` instances that share power state
and brightness. The primary display group contains the built-in display(s).
Virtual displays may create their own groups using
`VIRTUAL_DISPLAY_FLAG_OWN_DISPLAY_GROUP`. They may also be part of the device
display group using `VIRTUAL_DISPLAY_FLAG_DEVICE_DISPLAY_GROUP`. The
`DisplayGroupAllocator` assigns group IDs:

```java
// LogicalDisplayMapper events related to groups
public static final int DISPLAY_GROUP_EVENT_ADDED = 1;
public static final int DISPLAY_GROUP_EVENT_CHANGED = 2;
public static final int DISPLAY_GROUP_EVENT_REMOVED = 3;
```

Display groups affect power management -- when the default display group
goes to sleep, all displays in that group turn off together.

### 24.1.7 DisplayInfo and Overrides

The `DisplayInfo` object visible to applications is built through a layered
override mechanism:

1. **Base info** -- Derived from `DisplayDeviceInfo` of the primary
   display device (physical size, density, supported modes).
2. **DMS overrides** -- Display mode selection, user-disabled HDR types,
   frame rate overrides.
3. **WMS overrides** -- Window manager sets `DisplayInfo` fields for
   app-visible size (accounting for overscan, cutout, rotation). These are
   applied via `setDisplayInfoOverrideFromWindowManagerLocked()`.

The `WM_OVERRIDE_FIELDS` constant set in `DisplayInfoOverrides` defines
exactly which fields WMS may override. This prevents accidental clobbering of
hardware-derived values.

### 24.1.8 DisplayBlanker: Power State Coordination

The `DisplayBlanker` interface provides the bridge between
`DisplayPowerController` and SurfaceFlinger for display power state
changes. DMS implements an anonymous `DisplayBlanker` that coordinates
state changes across multiple displays:

```java
// frameworks/base/services/core/java/com/android/server/display/DisplayManagerService.java
private final DisplayBlanker mDisplayBlanker = new DisplayBlanker() {
    @Override
    public synchronized void requestDisplayState(int displayId, int state,
            float brightness, float sdrBrightness) {
        // Check if ALL displays are inactive or off
        boolean allInactive = true;
        boolean allOff = true;
        // ... iterate over mDisplayStates
        if (state == Display.STATE_OFF) {
            requestDisplayStateInternal(displayId, state, brightness, sdrBrightness);
        }
        if (stateChanged) {
            mDisplayPowerCallbacks.onDisplayStateChange(allInactive, allOff);
        }
        if (state != Display.STATE_OFF) {
            requestDisplayStateInternal(displayId, state, brightness, sdrBrightness);
        }
    }
};
```

The ordering is critical. For OFF transitions, the display state is set
before PowerManager is notified. For ON transitions, PowerManager is notified
first. This prevents race conditions where the system thinks the display
is on while it is still powering down.

### 24.1.9 Display Mode Director and the Vote System

`DisplayModeDirector` (in the `display/mode/` package) is the framework-side
policy engine. It translates high-level mode requests from many sources into
the `DesiredDisplayModeSpecs` that DMS hands to SurfaceFlinger. The sources are
app `setFrameRate` calls, the user's peak-refresh-rate setting, performance
hints, proximity, and skin temperature. It is built on a *vote* abstraction. Every input registers a
`Vote` at a fixed priority in `VotesStorage`. Then `VoteSummary` collapses the
votes for a display into a single resolved set of size and refresh-rate
constraints.

```mermaid
graph TD
    subgraph "Vote Sources"
        APP["App Request<br/>(RequestedRefreshRateVote)"]
        SET["Settings<br/>(SupportedRefreshRatesVote)"]
        PERF["Performance Hint<br/>(SystemRequestObserver)"]
        LOW["Low Power Mode<br/>(RefreshRateVote)"]
        PROX["Proximity<br/>(ProximitySensorObserver)"]
        SKIN["Skin Temperature<br/>(SkinThermalStatusObserver)"]
        HDR["HDR Preference<br/>(HdrPreferenceVote)"]
    end

    subgraph "DisplayModeDirector"
        VS["VotesStorage<br/>(priority-keyed Votes)"]
        SUM["VoteSummary<br/>(resolve conflicts)"]
        SPEC["DesiredDisplayModeSpecs"]
    end

    APP --> VS
    SET --> VS
    PERF --> VS
    LOW --> VS
    PROX --> VS
    SKIN --> VS
    HDR --> VS
    VS --> SUM
    SUM --> SPEC
    SPEC --> DMS_OUT["DisplayManagerService<br/>(applies to LogicalDisplay)"]
```

Each `Vote` is keyed by a numeric priority. `VoteSummary` resolves conflicts.
Higher-priority system constraints (thermal, low power) can narrow or veto the
ranges that lower-priority sources such as apps request.

The concrete vote classes (`SizeVote`, `RefreshRateVote`,
`SupportedRefreshRatesVote`, `RequestedRefreshRateVote`, `WorkDurationsVote`,
`HdrPreferenceVote`, and others) all live alongside `DisplayModeDirector` in
`frameworks/base/services/core/java/com/android/server/display/mode/`. Note that
the SurfaceFlinger-side selector is a separate C++ class, `RefreshRateSelector`
(Section 24.3.6). It picks the final hardware mode from this spec. The
framework never references it directly.

### 24.1.10 Handler Message Protocol

DMS uses a handler-based message protocol for asynchronous operations:

| Message | Constant | Purpose |
|---------|----------|---------|
| Register default adapters | `MSG_REGISTER_DEFAULT_DISPLAY_ADAPTERS` (1) | Boot-time adapter setup |
| Register additional adapters | `MSG_REGISTER_ADDITIONAL_DISPLAY_ADAPTERS` (2) | Post-boot adapter setup |
| Deliver display event | `MSG_DELIVER_DISPLAY_EVENT` (3) | Notify callbacks of display changes |
| Request traversal | `MSG_REQUEST_TRAVERSAL` (4) | Trigger SurfaceFlinger display configuration |
| Update viewport | `MSG_UPDATE_VIEWPORT` (5) | Update input viewport mappings |
| Load brightness configs | `MSG_LOAD_BRIGHTNESS_CONFIGURATIONS` (6) | Load brightness curves |
| Frame rate override event | `MSG_DELIVER_DISPLAY_EVENT_FRAME_RATE_OVERRIDE` (7) | Notify of FRO changes |
| Display group event | `MSG_DELIVER_DISPLAY_GROUP_EVENT` (8) | Notify of group additions/removals |
| Device state received | `MSG_RECEIVED_DEVICE_STATE` (9) | Process foldable state change |
| Dispatch pending events | `MSG_DISPATCH_PENDING_PROCESS_EVENTS` (10) | Batch event delivery |
| Deliver display snapshot | `MSG_DELIVER_DISPLAY_SNAPSHOT` (11) | Send a snapshot of all displays to a newly registered callback |

The `MSG_DELIVER_DISPLAY_SNAPSHOT` message (added so a freshly registered
listener receives the complete current display set in one batch) is defined at
`frameworks/base/services/core/java/com/android/server/display/DisplayManagerService.java:348`.

The `MSG_REQUEST_TRAVERSAL` message is particularly important. When
display configuration changes, DMS must schedule a traversal in
SurfaceFlinger. The traversal applies the new display parameters (layer stack
assignment, display projection, display mode).

---

## 24.2 DisplayArea Hierarchy

### 24.2.1 What Is a DisplayArea?

Below `DisplayContent` (the `WindowContainer` that represents a full logical
display), Android arranges windows into a tree of `DisplayArea` containers.
Each `DisplayArea` groups windows that share a common feature or Z-order
region. The class hierarchy is:

```mermaid
classDiagram
    class WindowContainer~T~ {
        +getChildCount()
        +getChildAt(index)
        +positionChildAt()
    }

    class DisplayArea~T~ {
        #mType: Type
        #mName: String
        #mFeatureId: int
        #mOrganizer: IDisplayAreaOrganizer
        +setIgnoreOrientationRequest()
    }

    class RootDisplayArea {
        +mFeatureId: int
    }

    class TaskDisplayArea {
        +getRootTaskCount()
    }

    class DisplayContent {
        +mDisplayId: int
    }

    class DisplayArea_Tokens {
        +addChild(WindowToken)
    }

    class DisplayArea_Dimmable {
        +dim layer support
    }

    WindowContainer <|-- DisplayArea
    DisplayArea <|-- DisplayArea_Dimmable
    DisplayArea_Dimmable <|-- RootDisplayArea
    DisplayArea <|-- TaskDisplayArea
    RootDisplayArea <|-- DisplayContent
    DisplayArea <|-- DisplayArea_Tokens
```

The Javadoc for `DisplayArea` explains the three flavors that enforce
Z-order correctness:

```
DisplayAreas come in three flavors:
- BELOW_TASKS: Can only contain BELOW_TASK DisplayAreas and WindowTokens
   that go below tasks.
- ABOVE_TASKS: Can only contain ABOVE_TASK DisplayAreas and WindowTokens
   that go above tasks.
- ANY: Can contain any kind of DisplayArea, and any kind of WindowToken
   or the Task container.
```

### 24.2.2 Feature IDs

Each `DisplayArea` carries a `mFeatureId` that identifies its purpose. The
standard feature IDs are defined in `DisplayAreaOrganizer`:

| Feature ID | Constant | Value | Purpose |
|-----------|----------|-------|---------|
| `FEATURE_ROOT` | `FEATURE_SYSTEM_FIRST` | 0 | Root of the hierarchy |
| `FEATURE_DEFAULT_TASK_CONTAINER` | `FEATURE_SYSTEM_FIRST + 1` | 1 | Default container for Tasks |
| `FEATURE_WINDOW_TOKENS` | `FEATURE_SYSTEM_FIRST + 2` | 2 | Container for non-Task window tokens |
| `FEATURE_ONE_HANDED` | `FEATURE_SYSTEM_FIRST + 3` | 3 | One-handed mode scaling |
| `FEATURE_TOP_LEVEL_ZOOM` | `FEATURE_SYSTEM_FIRST + 4` | 4 | Top-level zoom layer (the AOSP feature bound here is named "WindowedMagnification") |
| `FEATURE_FULLSCREEN_MAGNIFICATION` | `FEATURE_SYSTEM_FIRST + 5` | 5 | Fullscreen magnification |
| `FEATURE_IME_PLACEHOLDER` | `FEATURE_SYSTEM_FIRST + 7` | 7 | IME container position |
| `FEATURE_IME` | `FEATURE_SYSTEM_FIRST + 8` | 8 | Actual IME container |
| `FEATURE_WINDOWING_LAYER` | `FEATURE_SYSTEM_FIRST + 9` | 9 | Fallback windowing layer |
| `FEATURE_APP_ZOOM_OUT` | `FEATURE_SYSTEM_FIRST + 10` | 10 | App zoom-out support |

Vendor features use `FEATURE_VENDOR_FIRST` (10001) through
`FEATURE_VENDOR_LAST` (20001), allowing OEMs to define custom DisplayArea
hierarchy nodes (e.g., automotive rear-display areas, dual-screen features).

### 24.2.3 DisplayAreaPolicyBuilder

The `DisplayAreaPolicyBuilder` constructs the hierarchy tree by taking a set
of `Feature` definitions and building the necessary intermediate
`DisplayArea` nodes to satisfy the Z-ordering constraints.

The default hierarchy, built by `DisplayAreaPolicy.DefaultProvider` (in
`DisplayAreaPolicy.java`), looks like this:

```mermaid
graph TD
    DC["DisplayContent<br/>(RootDisplayArea, FEATURE_ROOT)"]
    WM["WindowedMagnification<br/>(FEATURE_TOP_LEVEL_ZOOM)"]
    BT["DisplayArea.Tokens<br/>(Wallpapers below tasks)"]
    TDA["TaskDisplayArea<br/>(FEATURE_DEFAULT_TASK_CONTAINER)"]
    ATI["DisplayArea.Tokens<br/>(Above tasks, below IME)"]
    IME["ImeContainers<br/>(FEATURE_IME_PLACEHOLDER)"]
    ATW["DisplayArea.Tokens<br/>(Above IME, below Magnification Overlay)"]
    MAG["DisplayArea.Tokens<br/>(TYPE_ACCESSIBILITY_MAGNIFICATION_OVERLAY and above)"]

    DC --> WM
    DC --> MAG
    WM --> BT
    WM --> TDA
    WM --> ATI
    WM --> IME
    WM --> ATW
```

The builder works by:

1. Collecting all `Feature` definitions, each targeting a range of window
   types (e.g., "WindowedMagnification" covers everything up to
   `TYPE_ACCESSIBILITY_MAGNIFICATION_OVERLAY`).
2. For each Z-order slot (the 36-layer model from window type constants),
   determining which features apply.
3. Creating intermediate `DisplayArea` nodes wherever a feature boundary
   crosses a Z-order boundary, splitting the tree to maintain correct
   ordering.

### 24.2.4 DisplayAreaGroup for Multi-Root Hierarchies

The builder supports multiple root hierarchies through
`DisplayAreaGroup`, which is critical for automotive and foldable devices.
The code example in `DisplayAreaPolicyBuilder` shows how to create
separate roots for front and rear displays:

```java
// Example from DisplayAreaPolicyBuilder Javadoc:
RootDisplayArea firstRoot = new RootDisplayArea(wmService, "FirstRoot",
        FEATURE_FIRST_ROOT);
DisplayAreaPolicyBuilder.HierarchyBuilder firstGroupHierarchy =
    new DisplayAreaPolicyBuilder.HierarchyBuilder(firstRoot)
        .setTaskDisplayAreas(firstTdaList);

return new DisplayAreaPolicyBuilder()
    .setRootHierarchy(rootHierarchy)
    .addDisplayAreaGroupHierarchy(firstGroupHierarchy)
    .setSelectRootForWindowFunc(selectRootForWindowFunc)
    .build(wmService, content);
```

The `selectRootForWindowFunc` is a `BiFunction<Integer, Bundle,
RootDisplayArea>` that routes each window token to the appropriate root
based on window type and launch options.

### 24.2.5 Hierarchy Validation Rules

The `DisplayAreaPolicyBuilder.validate()` method enforces strict structural
constraints on the hierarchy:

1. **Unique IDs for roots and TDAs**: Every `RootDisplayArea` and
   `TaskDisplayArea` must have a globally unique feature ID.
2. **Unique feature IDs per root**: `Feature` nodes below the same
   `RootDisplayArea` must have unique IDs. Features below different
   roots may share IDs, which enables cross-root organizing.
3. **Exactly one IME container**: The IME container must exist in exactly
   one hierarchy builder.
4. **Exactly one default TDA**: One `TaskDisplayArea` must have the ID
   `FEATURE_DEFAULT_TASK_CONTAINER`.
5. **ID range limit**: No ID may exceed `FEATURE_VENDOR_LAST` (20001).
6. **Valid windowing layer**: The root hierarchy must contain a windowing
   layer (`FEATURE_TOP_LEVEL_ZOOM` or `FEATURE_WINDOWING_LAYER`)
   at the top level. If absent, the builder automatically inserts a
   `FEATURE_WINDOWING_LAYER`.

```java
// frameworks/base/services/core/java/com/android/server/wm/DisplayAreaPolicyBuilder.java
if (!mRootHierarchyBuilder.hasValidWindowingLayer()) {
    mRootHierarchyBuilder.mFeatures.add(0 /* top level index */,
        new Feature.Builder(wmService.mPolicy, "WindowingLayer",
            FEATURE_WINDOWING_LAYER)
            .setExcludeRoundedCornerOverlay(false).all().build());
}
```

### 24.2.6 Feature Definition and Window Type Targeting

Each `Feature` targets a set of window types using a builder pattern
that supports ranges and exceptions:

```java
// Example: WindowedMagnification targets everything below
// the accessibility magnification overlay
new Feature.Builder(wmService.mPolicy, "WindowedMagnification",
        FEATURE_TOP_LEVEL_ZOOM)
    .upTo(TYPE_ACCESSIBILITY_MAGNIFICATION_OVERLAY)
    .except(TYPE_ACCESSIBILITY_MAGNIFICATION_OVERLAY)
    .setNewDisplayAreaSupplier(DisplayArea.Dimmable::new)
    .build()
```

The `Feature.Builder` methods:

- `all()` -- Target all window types
- `upTo(type)` -- Target all types up to and including the given type
- `except(type)` -- Exclude a specific type from the range
- `and(type)` -- Add a specific type to the set
- `setNewDisplayAreaSupplier()` -- Custom DisplayArea factory (e.g.,
  `Dimmable` for magnification dimming support)
- `setExcludeRoundedCornerOverlay()` -- Whether to exclude rounded corner
  overlay windows

### 24.2.7 The Build Algorithm

The `HierarchyBuilder.build()` method implements the core algorithm for
generating the DisplayArea tree:

```mermaid
flowchart TD
    A["Collect all Features"] --> B["Sort by Z-order precedence"]
    B --> C["For each Z-order slot (0..36):"]
    C --> D["Determine which Features<br/>include this slot"]
    D --> E{"Same Feature set as<br/>previous slot?"}
    E -->|"Yes"| F["Extend current leaf DA"]
    E -->|"No"| G["Create new intermediate<br/>DisplayArea nodes"]
    G --> H["Close DAs for Features<br/>that no longer apply"]
    H --> I["Open DAs for Features<br/>that newly apply"]
    I --> F
    F --> J{"More slots?"}
    J -->|"Yes"| C
    J -->|"No"| K["Attach TDA at APPLICATION_LAYER"]
    K --> L["Attach IME container"]
    L --> M["Complete hierarchy"]
```

The algorithm ensures that:

- A `DisplayArea` exists for each contiguous range of Z-order slots that
  share the same Feature set.
- Features that span only a subset of the Z-order space get their own
  nested `DisplayArea` nodes.
- The `TaskDisplayArea` is inserted at exactly `APPLICATION_LAYER`
  (the Z-order position between below-task and above-task windows).

### 24.2.8 DefaultSelectRootForWindowFunction

When multiple roots exist (e.g., automotive front/rear displays), the
`DefaultSelectRootForWindowFunction` routes window tokens:

```java
// frameworks/base/services/core/java/com/android/server/wm/DisplayAreaPolicyBuilder.java
public RootDisplayArea apply(@NonNull Integer windowType, @Nullable Bundle options) {
    if (mDisplayAreaGroupRoots.isEmpty()) {
        return mDisplayRoot;
    }

    // Select the RootDisplayArea set in options.
    if (options != null && options.containsKey(KEY_ROOT_DISPLAY_AREA_ID)) {
        final int rootId = options.getInt(KEY_ROOT_DISPLAY_AREA_ID);
        if (mDisplayRoot.mFeatureId == rootId) {
            return mDisplayRoot;
        }
        for (int i = mDisplayAreaGroupRoots.size() - 1; i >= 0; i--) {
            if (mDisplayAreaGroupRoots.get(i).mFeatureId == rootId) {
                return mDisplayAreaGroupRoots.get(i);
            }
        }
    }
    return mDisplayRoot;
}
```

The routing key is `KEY_ROOT_DISPLAY_AREA_ID` in the `ActivityOptions`
bundle, allowing launchers and system components to direct windows to
specific roots.

### 24.2.9 DisplayArea Organizers

Shell and SystemUI can register `IDisplayAreaOrganizer` implementations to
receive callbacks when specific feature DisplayAreas appear, change, or
vanish. This is the mechanism that enables:

- **One-handed mode**: Registers for `FEATURE_ONE_HANDED`, then scales and
  translates the DisplayArea.
- **Windowed magnification**: Registers the "WindowedMagnification" feature,
  which is bound to `FEATURE_TOP_LEVEL_ZOOM`.
- **App zoom-out**: Registers for `FEATURE_APP_ZOOM_OUT`.

The `DisplayAreaOrganizerController` manages the registration and dispatches
`onDisplayAreaAppeared`, `onDisplayAreaInfoChanged`, and
`onDisplayAreaVanished` callbacks. The organizer receives a
`SurfaceControl` leash that it can reparent or transform.

### 24.2.10 Orientation Handling in DisplayAreas

`DisplayArea` has a critical role in orientation management through the
`mSetIgnoreOrientationRequest` flag. When set, the DisplayArea ignores
fixed-orientation requests from apps below it, showing them in letterbox
instead of rotating the entire display:

```java
// frameworks/base/services/core/java/com/android/server/wm/DisplayArea.java
boolean setIgnoreOrientationRequest(boolean ignoreOrientationRequest) {
    if (mSetIgnoreOrientationRequest == ignoreOrientationRequest) {
        return false;
    }
    mSetIgnoreOrientationRequest = ignoreOrientationRequest;
    // Check whether we should notify Display to update orientation
    // ...
}
```

This is used on large-screen devices (tablets, foldables in open posture)
where rotating the entire display for a portrait-only app would be
undesirable. The DisplayArea suppresses the orientation request, and the
app is shown letterboxed within the current display orientation.

---

## 24.3 Display Refresh and VSYNC

### 24.3.1 The VSYNC Pipeline

VSYNC (Vertical Synchronization) is the heartbeat of the display system.
Every frame displayed on screen begins with a VSYNC signal from the
display hardware. Android's VSYNC pipeline transforms raw hardware interrupts
into precisely timed callbacks at multiple points in the rendering chain.

```mermaid
graph LR
    subgraph "Hardware"
        HWV["HW VSYNC<br/>(display panel interrupt)"]
    end

    subgraph "SurfaceFlinger Scheduler"
        VP["VSyncPredictor<br/>(timing model)"]
        VD["VSyncDispatchTimerQueue<br/>(callback scheduling)"]
        ET_SF["EventThread<br/>(sf)"]
        ET_APP["EventThread<br/>(app)"]
    end

    subgraph "App Process"
        CH["Choreographer"]
        VRI2["ViewRootImpl"]
        APP["Application<br/>onDraw()"]
    end

    HWV -->|"timestamp samples"| VP
    VP -->|"predicted VSYNC"| VD
    VD -->|"sf callback"| ET_SF
    VD -->|"app callback"| ET_APP
    ET_APP -->|"VSYNC event via BitTube"| CH
    CH -->|"doFrame()"| VRI2
    VRI2 -->|"measure/layout/draw"| APP
    ET_SF -->|"wakeup"| CE2["CompositionEngine<br/>present()"]
```

### 24.3.2 VSyncPredictor: The Timing Model

`VSyncPredictor` maintains a linear regression model of VSYNC timing.
It does not rely only on the latest hardware timestamp. It collects a
history of timestamps and fits a line (slope + intercept) to predict future
VSYNC events:

```cpp
// frameworks/native/services/surfaceflinger/Scheduler/VSyncPredictor.h
struct Model {
    nsecs_t slope;     // period between VSYNCs
    nsecs_t intercept; // phase offset
};
```

The predictor accepts timestamps via `addVsyncTimestamp()`, filters outliers
(using `outlierTolerancePercent`), and requires a minimum number of samples
(`minimumSamplesForPrediction`) before generating predictions. This
filtering is essential because hardware VSYNC timestamps can jitter by
tens of microseconds due to display controller timing granularity.

The `nextAnticipatedVSyncTimeFrom()` method returns the next predicted
VSYNC time from a given timepoint, which is used by the dispatch system to
schedule callbacks precisely.

### 24.3.3 VSyncDispatchTimerQueue: Callback Scheduling

`VSyncDispatchTimerQueue` translates predicted VSYNC times into actual
timer-based wakeups. Each registered callback is represented by a
`VSyncDispatchTimerQueueEntry` with three states:

```mermaid
stateDiagram-v2
    [*] --> Disarmed
    Disarmed --> Armed : schedule
    Armed --> Running : timer fires, executing
    Running --> Disarmed : callback completes
    Armed --> Disarmed : cancel
```

Each entry carries `ScheduleTiming` that specifies:

- **workDuration** -- how long before the VSYNC the callback needs to wake
  up (e.g., app rendering might need 16ms)
- **readyDuration** -- additional time needed after work completes before
  the VSYNC deadline
- **lastVsync** -- the VSYNC the callback was last scheduled against
  (a `committedVsyncOpt` field additionally records the VSYNC that was
  committed to the callback)

The timer queue coalesces callbacks that are close in time (within
`timerSlack`) into a single timer wakeup, reducing the number of context
switches.

### 24.3.4 EventThread: VSYNC Distribution to Clients

Two `EventThread` instances run in SurfaceFlinger:

1. **sf EventThread** -- Wakes SurfaceFlinger's main loop for composition.
2. **app EventThread** -- Distributes VSYNC events to applications via
   `IDisplayEventConnection` / `BitTube`.

`EventThreadConnection` wraps a `BitTube` (a socket pair) for zero-copy
VSYNC event delivery to the client. The connection supports three request
modes:

```cpp
// frameworks/native/services/surfaceflinger/Scheduler/EventThread.h
enum class VSyncRequest {
    None = -2,        // No VSYNC events
    Single = -1,      // Wake for next two frames (avoid scheduler overhead)
    SingleSuppressCallback = 0,  // Wake for next frame only
    Periodic = 1,     // Continuous VSYNC delivery
    // Values > 1 specify a divisor (every Nth VSYNC)
};
```

### 24.3.5 Choreographer: Java-Side VSYNC Consumption

On the Java side, `Choreographer` receives VSYNC events from the app
EventThread through a `DisplayEventReceiver` and dispatches them to
registered callbacks in priority order:

1. **CALLBACK_INPUT** -- Input event processing
2. **CALLBACK_ANIMATION** -- Property animations, Transitions
3. **CALLBACK_INSETS_ANIMATION** -- WindowInsets animations
4. **CALLBACK_TRAVERSAL** -- View measure/layout/draw
5. **CALLBACK_COMMIT** -- Post-draw commit

Each Activity's `ViewRootImpl` registers a `CALLBACK_TRAVERSAL` with
Choreographer. When `requestLayout()` or `invalidate()` is called, the
ViewRootImpl schedules itself with Choreographer, which waits for the next
VSYNC before executing the traversal.

### 24.3.6 RefreshRateSelector: Display Mode Selection

`RefreshRateSelector` is the policy engine that selects the optimal display
refresh rate from the modes supported by the hardware. It considers
multiple inputs:

```mermaid
graph TD
    subgraph "Layer Votes"
        LR1["Layer 1: ExplicitExact 60Hz"]
        LR2["Layer 2: Heuristic 90Hz"]
        LR3["Layer 3: NoVote"]
        LR4["Layer 4: ExplicitCategory Normal"]
    end

    subgraph "Global Signals"
        IDLE["Idle timer expired"]
        TOUCH["Touch active"]
        PWR["Power hint"]
    end

    subgraph "Policy"
        DMP["DisplayManager Policy<br/>(primaryRanges, appRequestRanges)"]
        OVR["Override Policy<br/>(CTS testing)"]
    end

    LR1 --> RRS["RefreshRateSelector"]
    LR2 --> RRS
    LR3 --> RRS
    LR4 --> RRS
    IDLE --> RRS
    TOUCH --> RRS
    PWR --> RRS
    DMP --> RRS
    OVR --> RRS
    RRS --> MODE["Selected FrameRateMode<br/>(e.g., 120Hz display, 60Hz render)"]
```

The `LayerVoteType` enum captures the different ways a layer can express
its refresh rate preference:

| Vote Type | Description |
|-----------|-------------|
| `NoVote` | Layer does not care about refresh rate |
| `Min` | Requests minimum available rate (power saving) |
| `Max` | Requests maximum available rate (smoothness) |
| `Heuristic` | Platform-calculated rate from content analysis |
| `ExplicitDefault` | App-requested rate with Default compatibility |
| `ExplicitExactOrMultiple` | App-requested rate, exact or integer multiple |
| `ExplicitExact` | App-requested rate, exact match only |
| `ExplicitGte` | App-requested rate, greater-than-or-equal |
| `ExplicitCategory` | App-requested frame rate category (Normal/High) |

The selector operates under a `Policy` that defines:

- `defaultMode` -- the mode to use when there are no strong preferences
- `primaryRanges` -- the physical and render FPS ranges
- `appRequestRanges` -- the app-visible FPS ranges
- `allowGroupSwitching` -- whether to switch between mode groups
- `idleScreenConfigOpt` -- idle timer configuration

The kMinSupportedFrameRate is 20 Hz -- below this, content would appear
visibly choppy. Frame rate categories define thresholds: Normal starts at
60 Hz, High starts at 90 Hz.

### 24.3.7 Scheduler: Orchestrating Frame Production

The `Scheduler` class is the top-level coordinator that ties together VSYNC
prediction, event threading, and mode selection. It inherits from both
`IEventThreadCallback` and `MessageQueue`:

```cpp
// frameworks/native/services/surfaceflinger/Scheduler/Scheduler.h
class Scheduler : public IEventThreadCallback, android::impl::MessageQueue {
    // ...
};
```

Key concepts:

- **Pacesetter display**: In multi-display configurations, one physical
  display is designated the "pacesetter" that drives the composition
  cadence. The scheduler uses `designatePacesetterDisplay()` to select it
  automatically, or `forcePacesetterDisplay()` to override.

- **VsyncModulator**: Adjusts VSYNC offsets dynamically based on workload.
  When a frame is about to miss its deadline, the modulator can advance
  the app VSYNC phase to give more rendering time.

- **LayerHistory**: Tracks per-layer frame production rates using heuristics
  to provide `LayerRequirement` inputs to `RefreshRateSelector`.

### 24.3.8 VsyncConfiguration: Phase Offsets

`VsyncConfiguration` maps refresh rates to VSYNC offset configurations.
Each configuration defines timing for three scenarios:

```cpp
// frameworks/native/services/surfaceflinger/Scheduler/include/scheduler/VsyncConfig.h
struct VsyncConfigSet {
    VsyncConfig early;     // During transaction processing
    VsyncConfig earlyGpu;  // During GPU composition
    VsyncConfig late;      // Normal steady-state
    std::chrono::nanoseconds hwcMinWorkDuration;  // Earliest-present calculation
    // ...
};
```

Each `VsyncConfig` contains:

- **sfOffset** / **sfWorkDuration**: When SurfaceFlinger wakes relative
  to VSYNC
- **appOffset** / **appWorkDuration**: When apps wake relative to VSYNC

The offset strategy:

- **Late (normal)**: App wakes early in the VSYNC period, renders, then
  SF wakes later to composite and present. This maximizes the time
  available for app rendering.
- **Early (transaction heavy)**: Both app and SF wake earlier to handle
  the extra transaction processing work.
- **Early GPU (GPU composition)**: SF wakes earlier because GPU composition
  takes longer than HWC overlay composition.

The legacy `PhaseOffsets` implementation used fixed nanosecond offsets.
The modern `WorkDuration` implementation uses duration-based scheduling
that adapts better to different refresh rates.

### 24.3.9 VsyncModulator: Dynamic Offset Switching

`VsyncModulator` switches between Early, EarlyGpu, and Late VSYNC
configurations based on runtime conditions:

```cpp
// frameworks/native/services/surfaceflinger/Scheduler/VsyncModulator.h
class VsyncModulator : public IBinder::DeathRecipient {
    static constexpr int MIN_EARLY_TRANSACTION_FRAMES = 2;
    static constexpr int MIN_EARLY_GPU_FRAMES = 2;
    // ...
};
```

The modulator maintains frame counters:

- **Early transaction frames**: After a transaction is scheduled, keep
  early offsets for at least `MIN_EARLY_TRANSACTION_FRAMES` (2) frames
  plus a time delay (`MIN_EARLY_TRANSACTION_TIME`). This avoids races
  with transaction commit.
- **Early GPU frames**: After GPU composition is used, keep early GPU
  offsets for `MIN_EARLY_GPU_FRAMES` (2) frames as a low-pass filter
  against alternating composition strategies.

The state transitions:

```mermaid
stateDiagram-v2
    Late --> Early : setTransactionSchedule
    Early --> Late : frames elapsed,<br/>no pending tx
    Late --> EarlyGpu : onDisplayRefresh<br/>usedGpu=true
    EarlyGpu --> Late : frames elapsed,<br/>no GPU comp
    Early --> EarlyGpu : onDisplayRefresh<br/>usedGpu=true
    EarlyGpu --> Early : setTransactionSchedule
    Late --> Early : onRefreshRateChangeInitiated
    Early --> Late : onRefreshRateChangeCompleted
```

### 24.3.10 VsyncSchedule: Per-Display VSYNC

`VsyncSchedule` encapsulates the complete VSYNC infrastructure for a
single physical display:

- A `VSyncTracker` (usually `VSyncPredictor`) for timing model
- A `VSyncDispatch` (usually `VSyncDispatchTimerQueue`) for callback
  scheduling
- A `VsyncController` for receiving hardware VSYNC timestamps

In multi-display configurations, each physical display has its own
`VsyncSchedule`. The pacesetter display's schedule drives the main
composition loop, while secondary displays use their own schedules
for VSYNC event distribution.

### 24.3.11 Frame Timeline

Android's `FrameTimeline` (in the Scheduler directory) tracks the lifecycle
of every frame through the system, recording:

- Expected and actual app render start times
- Expected and actual presentation times (VSYNC)
- GPU completion fences
- Present fences from the display

This data powers the `dumpsys SurfaceFlinger --frametimeline` debugging
output and feeds into `perfetto` traces for performance analysis. In Android 17
r2, Graphics Composer3 V6 adds `vsyncId` to `DisplayCommand`
(`hardware/interfaces/graphics/composer/aidl/android/hardware/graphics/composer3/DisplayCommand.aidl:222`).
SurfaceFlinger passes the `FrameTimeline` token into the HAL so frame sequences
stay traceable end to end.

### 24.3.12 Idle Timer and Power Optimization

The `RefreshRateSelector` supports an idle screen configuration that
reduces refresh rate when the display content is static:

```cpp
// RefreshRateSelector.h
struct Policy {
    // ...
    std::optional<gui::DisplayModeSpecs::IdleScreenRefreshRateConfig>
        idleScreenConfigOpt;
};
```

The `OneShotTimer` in the Scheduler fires after a configurable idle
period. It then signals the `RefreshRateSelector` to lower the refresh
rate. Any new content update (buffer queue activity, touch event) resets
the timer. This is a significant power optimization. A phone that shows a
static document drops from 120 Hz to 60 Hz (or lower) after a few
seconds of inactivity.

### 24.3.13 SmallAreaDetection

`SmallAreaDetectionAllowMappings` enables per-UID small-area detection
thresholds. When enabled, SurfaceFlinger can reduce the refresh rate for
layers that update only a small percentage of the screen (e.g., a blinking
cursor). Those layers then cannot force the entire display to run at a
high refresh rate. The `SmallAreaDetectionController` in
`DisplayManagerService` manages the allow-list of UIDs.

---

## 24.4 Screen Rotation

### 24.4.1 DisplayRotation: The Policy Engine

`DisplayRotation` owns the mapping between the requested
orientation (from the topmost Activity) and the actual physical rotation
of the display. It resides in `WindowManagerService` and is instantiated
per-`DisplayContent`:

```java
// frameworks/base/services/core/java/com/android/server/wm/DisplayRotation.java
public class DisplayRotation {
    private final WindowManagerService mService;
    private final DisplayContent mDisplayContent;
    private final DisplayPolicy mDisplayPolicy;
    private final FoldController mFoldController;
    private final DeviceStateController mDeviceStateController;
    private final DisplayRotationCoordinator mDisplayRotationCoordinator;
    // ...
}
```

The rotation decision pipeline:

```mermaid
flowchart TD
    A["Activity requests orientation<br/>(screenOrientation attribute)"] --> B["DisplayRotation.updateOrientation()"]
    B --> C{"Orientation locked<br/>by user setting?"}
    C -->|Yes| D["Use user rotation"]
    C -->|No| E["rotationForOrientation()"]
    E --> F{"Fixed to user<br/>rotation mode?"}
    F -->|Yes| G["User rotation"]
    F -->|No| H["Sensor-based rotation"]
    H --> I{"Lid open?<br/>Dock mode?"}
    I -->|Lid/dock| J["Use lid/dock rotation"]
    I -->|Normal| K["Sensor orientation"]
    K --> L["OrientationListener<br/>(SensorManager)"]
    L --> M["proposedRotation"]
    M --> N["Apply rotation"]
```

### 24.4.2 Rotation Lifecycle

When a rotation occurs, the system must coordinate multiple subsystems:

```mermaid
sequenceDiagram
    participant Sensor as OrientationListener
    participant DR as DisplayRotation
    participant DC as DisplayContent
    participant WMS as WindowManagerService
    participant SF as SurfaceFlinger
    participant Shell as Shell Transitions

    Sensor->>DR: onProposedRotationChanged(rotation)
    DR->>DC: updateOrientation()
    DC->>DC: Calculate new rotation
    DC->>WMS: sendNewConfiguration()
    WMS->>Shell: Request CHANGE transition
    Shell->>SF: Set display projection (new rotation)
    SF->>SF: Apply rotation transform
    Shell->>Shell: Play rotation animation
    Note over Shell: Wait for windows to redraw
    Shell->>WMS: Transition complete
```

### 24.4.3 SeamlessRotator: Zero-Flicker Rotation

`SeamlessRotator` enables rotation without a blackout screen by applying
counter-transforms to individual windows. During seamless rotation, each
window's `SurfaceControl` is transformed to undo the display rotation.
As a result, from the user's perspective, the content appears stationary while the
display orientation changes underneath.

The constructor computes the transform matrix:

```java
// frameworks/base/services/core/java/com/android/server/wm/SeamlessRotator.java
public SeamlessRotator(@Rotation int oldRotation, @Rotation int newRotation,
        DisplayInfo info, boolean applyFixedTransformationHint) {
    // Convert from old logical coords -> physical coords -> new logical coords
    CoordinateTransforms.transformLogicalToPhysicalCoordinates(
            oldRotation, pW, pH, mTransform);
    CoordinateTransforms.transformPhysicalToLogicalCoordinates(
            newRotation, pW, pH, tmp);
    mTransform.postConcat(tmp);
}
```

The `unrotate()` method applies this transform to each window's
`SurfaceControl`:

```java
public void unrotate(Transaction transaction, WindowContainer win) {
    applyTransform(transaction, win.getSurfaceControl());
    float[] winSurfacePos = {win.mLastSurfacePosition.x, win.mLastSurfacePosition.y};
    mTransform.mapPoints(winSurfacePos);
    transaction.setPosition(win.getSurfaceControl(), winSurfacePos[0], winSurfacePos[1]);
}
```

`mApplyFixedTransformHint` also sets a buffer transform hint on the
SurfaceControl. With this hint, graphic producers (e.g., the app's
`Surface`) do not allocate buffers in the new orientation prematurely.
The hint pins the expected buffer orientation to the old rotation until
the producer catches up.

### 24.4.4 AsyncRotationController: Non-Activity Windows

While activities can redraw in the new orientation, non-activity windows
(status bar, navigation bar, screen decor overlays) may take additional
frames to update. `AsyncRotationController` manages their appearance during
the transition:

```java
// frameworks/base/services/core/java/com/android/server/wm/AsyncRotationController.java
class AsyncRotationController extends FadeAnimationController
        implements Consumer<WindowState> {
    private final ArrayMap<WindowToken, Operation> mTargetWindowTokens;
    // ...
}
```

The controller supports four transition operations:

| Op | Constant | Behavior |
|----|----------|----------|
| `OP_LEGACY` | 0 | Legacy non-transition path |
| `OP_APP_SWITCH` | 1 | App open/close with rotation (fade out, then fade in) |
| `OP_CHANGE` | 2 | Normal rotation (hide via parent leash, fade in when redrawn) |
| `OP_CHANGE_MAY_SEAMLESS` | 3 | Potentially seamless (shell decides) |

For seamless rotation of system windows (e.g., screen decor overlays that
must be seamless), the controller requests individual sync transactions.
It applies the `SeamlessRotator` counter-transform to each window token.

### 24.4.5 Foldable Rotation Coordination

The `FoldController` (inner class of `DisplayRotation`) handles rotation
during fold/unfold events. It introduces a `FOLDING_RECOMPUTE_CONFIG_DELAY_MS`
(800ms) delay when folding to closed state, preventing configuration
changes and visual jumps during the mechanical folding motion.

`DisplayRotationCoordinator` synchronizes rotation across multiple displays
(e.g., inner and outer displays of a foldable). When the default display
changes rotation, it notifies other displays through a callback mechanism
so they can coordinate their own rotation responses.

### 24.4.6 Rotation History and Debugging

`DisplayRotation` maintains a `RotationHistory` ring buffer that records
every rotation change with timestamp, source (sensor, user, policy), old
rotation, and new rotation. This is invaluable for debugging rotation
issues:

```
dumpsys window | grep -A 20 "RotationHistory"
```

Similarly, `RotationLockHistory` tracks when rotation lock was toggled
and by which mechanism (user setting, device state, camera compat).

### 24.4.7 DisplayRotationReversionController

The `DisplayRotationReversionController` handles cases where the display
rotation should be temporarily overridden:

| Reversion Type | Constant | Trigger |
|---------------|----------|---------|
| Camera compat | `REVERSION_TYPE_CAMERA_COMPAT` | Camera app needs specific orientation |
| Half fold | `REVERSION_TYPE_HALF_FOLD` | Device in tabletop posture |
| No sensor | `REVERSION_TYPE_NOSENSOR` | Sensor disabled/unavailable |

When a reversion is active, `DisplayRotation` uses the reverted rotation
instead of the sensor-detected rotation. Reversions are stacked and
unwound in order.

### 24.4.8 Rotation and Transitions Integration

Screen rotation is deeply integrated with Shell Transitions (Chapter 23).
When rotation changes, the transition system:

1. **Captures a screenshot** of the pre-rotation state (or uses
   `SeamlessRotator` for seamless transitions).
2. **Starts a CHANGE transition** that includes the DisplayContent.
3. **Coordinates with `AsyncRotationController`** to handle non-activity
   windows.
4. **Plays the rotation animation** (usually a crossfade from screenshot
   to live content).
5. **Waits for all windows to redraw** in the new orientation before
   completing the transition.

The legacy rotation path (pre-Shell Transitions) used a
`ScreenRotationAnimation` that rendered a GPU-accelerated rotation
of the pre-rotation screenshot. The new path delegates this entirely
to Shell, which can apply more sophisticated animations.

---

## 24.5 Foldable Display Support

### 24.5.1 DeviceStateManagerService: The State Machine

`DeviceStateManagerService` manages the physical configuration of
variable-state devices like foldables. It is the central authority for
answering "what posture is the device in right now?"

```java
// frameworks/base/services/core/java/com/android/server/devicestate/
//     DeviceStateManagerService.java
public final class DeviceStateManagerService extends SystemService {
    private final DeviceStatePolicy mDeviceStatePolicy;
    private final BinderService mBinderService;
    // ...
}
```

Each device state is described by a `DeviceState` whose behavior is encoded as
a set of integer *property* constants. These constants are defined in the public
API class `android.hardware.devicestate.DeviceState`
(`frameworks/base/core/java/android/hardware/devicestate/DeviceState.java`), not
in the service itself:

| Property | Description |
|----------|-------------|
| `PROPERTY_FOLDABLE_HARDWARE_CONFIGURATION_FOLD_IN_CLOSED` | Device is fully folded |
| `PROPERTY_FOLDABLE_HARDWARE_CONFIGURATION_FOLD_IN_HALF_OPEN` | Tabletop/tent posture |
| `PROPERTY_FOLDABLE_HARDWARE_CONFIGURATION_FOLD_IN_OPEN` | Fully unfolded |
| `PROPERTY_FOLDABLE_DISPLAY_CONFIGURATION_INNER_PRIMARY` | Inner display is primary |
| `PROPERTY_FOLDABLE_DISPLAY_CONFIGURATION_OUTER_PRIMARY` | Outer display is primary |
| `PROPERTY_FEATURE_DUAL_DISPLAY_INTERNAL_DEFAULT` | Dual display mode |
| `PROPERTY_FEATURE_REAR_DISPLAY` | Rear display mode |
| `PROPERTY_POWER_CONFIGURATION_TRIGGER_SLEEP` | This state triggers sleep |
| `PROPERTY_POWER_CONFIGURATION_TRIGGER_WAKE` | This state triggers wake |

When VINTF declares `IDeviceStateService.DESCRIPTOR + "/default"`,
`DeviceStateManagerService.onStart()` (`DeviceStateManagerService.java:286-289`)
also publishes `HalService` (`IDeviceStateService.Stub`, `:1330-1446`). This
vendor-facing AIDL HAL (`frameworks/hardware/interfaces/devicestate/aidl/android/frameworks/devicestate/IDeviceStateService.aidl:21-45`)
lets native vendor clients call `registerListener()` with an
`IDeviceStateListener` (`IDeviceStateListener.aidl:22-30`). `HalService` maps
active foldable properties into `DeviceStateConfiguration.deviceProperties`
bitflags (`DeviceStateConfiguration.aidl:28-80`) and pushes updates over
`oneway` Binder callbacks. See Chapter 10 (Section 10.7) for the framework HAL
surface.

### 24.5.2 Device State Providers

The `DeviceStateProvider` interface supplies the physical device state.
`FoldableDeviceStateProvider` is the standard implementation that reads
from the hinge angle sensor and hall effect sensor to determine the fold
posture. The provider reports state changes to `DeviceStateManagerService`,
which then consults the `DeviceStatePolicy` to determine the appropriate
system response. The foldable provider and policy ship in the dedicated
`frameworks/base/services/foldables/devicestateprovider/` module
(`FoldableDeviceStateProvider.java`, `BookStyleDeviceStatePolicy.java`), while
the abstract `DeviceStatePolicy` base class lives in
`frameworks/base/services/core/java/com/android/server/devicestate/`.

```mermaid
graph TD
    subgraph "Hardware"
        HA["Hinge Angle Sensor"]
        HE["Hall Effect Sensor"]
    end

    subgraph "DeviceStateManagerService"
        FDSP["FoldableDeviceStateProvider"]
        DSMS2["DeviceStateManagerService"]
        DSP["DeviceStatePolicy<br/>(BookStyleDeviceStatePolicy)"]
    end

    subgraph "Consumers"
        DMS2["DisplayManagerService"]
        WMS2["WindowManagerService"]
        PM["PowerManager"]
    end

    HA --> FDSP
    HE --> FDSP
    FDSP -->|"new base state"| DSMS2
    DSMS2 -->|"configureDeviceForState()"| DSP
    DSMS2 -->|"committed state"| DMS2
    DSMS2 -->|"committed state"| WMS2
    DSMS2 -->|"wake/sleep trigger"| PM
```

### 24.5.3 LogicalDisplayMapper: Display Swapping

`LogicalDisplayMapper` is the key component that makes foldable display
transitions work. When the device transitions between states (e.g., from
CLOSED to OPEN), the mapper must:

1. **Identify which physical displays are enabled** in the new state. Use
   `DeviceStateToLayoutMap` for this. It maps device state identifiers to
   `Layout` objects, which describe the active displays and their
   positions.

2. **Swap the underlying `DisplayDevice`** for the default `LogicalDisplay`.
   The logical display ID (0) stays the same, but its backing physical
   display changes from outer to inner (or vice versa).

3. **Manage the transition** with `mIsInTransition` flags and a timeout
   (`TIMEOUT_STATE_TRANSITION_MILLIS = 500ms`) to handle cases where the
   transition takes too long.

```mermaid
sequenceDiagram
    participant DSM as DeviceStateManagerService
    participant DMS3 as DisplayManagerService
    participant LDM2 as LogicalDisplayMapper
    participant LD as LogicalDisplay (ID=0)

    DSM->>DMS3: onStateChanged(STATE_OPEN)
    DMS3->>LDM2: setDeviceStateLocked(STATE_OPEN)
    LDM2->>LDM2: Look up Layout for STATE_OPEN
    LDM2->>LDM2: Mark displays in transition
    Note over LDM2: Layout says: inner display enabled,<br/>outer display disabled
    LDM2->>LD: setPrimaryDisplayDeviceLocked(innerDevice)
    LDM2->>LDM2: Send LOGICAL_DISPLAY_EVENT_SWAPPED
    LDM2->>LDM2: Disable outer LogicalDisplay
    LDM2->>DMS3: Listener.onLogicalDisplayEvent(SWAPPED)
    DMS3->>DMS3: Notify WindowManager of display change
```

The mapper emits specific events for different scenarios. The full set of
event bits is defined in
`frameworks/base/services/core/java/com/android/server/display/LogicalDisplayEvent.java`
(extracted from `LogicalDisplayMapper.java` in Android 17 r2);
the ones relevant to display swapping are:

```java
public static final int LOGICAL_DISPLAY_EVENT_SWAPPED = 1 << 3;
public static final int LOGICAL_DISPLAY_EVENT_DEVICE_STATE_TRANSITION = 1 << 5;
```

Android 17 also carries dedicated bits for connected (external) displays
and for the device-state lifecycle. These are
`LOGICAL_DISPLAY_EVENT_CONNECTED` (`1 << 7`),
`LOGICAL_DISPLAY_EVENT_DISCONNECTED` (`1 << 8`),
`LOGICAL_DISPLAY_EVENT_REFRESH_RATE_CHANGED` (`1 << 9`),
`LOGICAL_DISPLAY_EVENT_STATE_CHANGED` (`1 << 10`), and
`LOGICAL_DISPLAY_EVENT_COMMITTED_STATE_CHANGED` (`1 << 11`). The connect and
disconnect events are distinct from add and remove. A display can be
physically connected (and reported to apps that opted in) before the system
decides to enable a `LogicalDisplay` for it.

To centralize this event diffing, Android adds `LogicalDisplayEventController`
(`frameworks/base/services/core/java/com/android/server/display/LogicalDisplayEventController.java:53-410`),
gated by `logical_display_event_controller_enabled`
(`display_flags.aconfig:280`, enabled read-only in `cp3a`).
`LogicalDisplayMapper.updateLogicalDisplaysLocked()`
(`LogicalDisplayMapper.java:910-915,1131-1183`) delegates display state diffing
to `updateLogicalDisplayStateLocked()`
(`LogicalDisplayEventController.java:222-304`) and group diffing to
`updateDisplayGroupStateLocked()` (`:307-323`). The controller tracks
`UPDATE_STATE_NEW`, `UPDATE_STATE_TRANSITION`, and `UPDATE_STATE_UPDATED` per
display. Then `sendPendingEventsLocked()` (`:326-353`) fires
`onDisplaysChangedLocked()` for `DISPLAYS_CHANGED_LISTENER_EVENT_MASK` changes
and orders logical-display and group callbacks sequentially.

### 24.5.4 BookStyleDeviceStatePolicy

For book-style foldables (where the fold axis is vertical, like a book),
`BookStyleDeviceStatePolicy` extends `DeviceStatePolicy` to manage:

- **Outer-to-inner transitions**: When unfolding, the outer display content
  is migrated to the inner display. The policy coordinates with
  `DisplayManagerService` and `WindowManagerService` to ensure apps see
  a smooth transition.

- **Rear display mode**: Allows using the outer display as a viewfinder
  while the device is open, with the inner display facing away from the
  user. This mode is enabled by `PROPERTY_FEATURE_REAR_DISPLAY`.

- **Dual display mode**: Both inner and outer displays active simultaneously,
  enabled by `PROPERTY_FEATURE_DUAL_DISPLAY_INTERNAL_DEFAULT`.

### 24.5.5 Concurrent Displays

Modern foldables can run both displays simultaneously. The
`DisplayTopologyCoordinator` manages the spatial relationship between
displays, and the `DisplayTopologyStore` interface persists the topology
configuration. In Android 17 its concrete implementation is
`DisplayTopologyXmlStore`
(`frameworks/base/services/core/java/com/android/server/display/DisplayTopologyXmlStore.java`).
It writes a per-user `display_topology.xml` under the credential-encrypted
system directory. Section 24.12 covers the multi-display topology API in full.
When concurrent displays are active, the system:

- Assigns separate `DisplayGroup` instances if the displays serve
  different purposes
- Applies stricter thermal brightness throttling (the thermal data ID
  changes in concurrent mode)
- Routes input events to the correct display based on touch coordinates

### 24.5.6 DeviceStateToLayoutMap

`DeviceStateToLayoutMap` provides the mapping from device state identifiers
to `Layout` objects that describe which displays are active and their
positions. The default state `STATE_DEFAULT` maps to the initial layout
with a single default display. Each layout specifies:

- Which `DisplayDevice`s are enabled
- The position of each display (front, rear, unknown)
- The `DisplayGroup` name for each display
- Lead/follower relationships between displays (for brightness)

```mermaid
graph TD
    subgraph "Device State: CLOSED (0)"
        LC["Layout: outer display enabled<br/>Position: FRONT"]
    end

    subgraph "Device State: HALF_OPEN (1)"
        LH["Layout: inner display enabled<br/>Position: FRONT"]
    end

    subgraph "Device State: OPEN (2)"
        LO["Layout: inner display enabled<br/>Position: FRONT"]
    end

    subgraph "Device State: REAR (3)"
        LR["Layout: outer display enabled<br/>Position: REAR"]
    end

    subgraph "Device State: DUAL (4)"
        LD["Layout: both displays enabled<br/>Inner: FRONT, Outer: REAR"]
    end
```

### 24.5.7 Display Swapping Events

During a display swap, the `LogicalDisplayMapper` emits a carefully
ordered sequence of events:

```mermaid
sequenceDiagram
    participant LDM3 as LogicalDisplayMapper
    participant DMS6 as DisplayManagerService
    participant WMS3 as WindowManagerService
    participant APPS as Applications

    LDM3->>DMS6: LOGICAL_DISPLAY_EVENT_DEVICE_STATE_TRANSITION
    Note over DMS6: Transition begins, display may flicker
    LDM3->>DMS6: LOGICAL_DISPLAY_EVENT_SWAPPED
    DMS6->>WMS3: Display configuration changed
    WMS3->>WMS3: Recalculate DisplayContent bounds
    WMS3->>APPS: Configuration change callbacks
    LDM3->>DMS6: LOGICAL_DISPLAY_EVENT_BASIC_CHANGED
    Note over DMS6: Transition complete, new display active
```

The `TIMEOUT_STATE_TRANSITION_MILLIS` (500ms) guard ensures that a stalled
transition does not leave the system in an indeterminate state.

### 24.5.8 FoldSettingProvider

`FoldSettingProvider` wraps the `Settings.System.FOLD_LOCK_BEHAVIOR`
setting, which controls what happens to the device when it is folded. It
exposes three predicates:

- `shouldStayAwakeOnFold()` -- the device remains awake and unlocked when
  folded
- `shouldSelectiveStayAwakeOnFold()` -- the device stays awake only while
  apps hold wakelocks (the default behavior)
- `shouldSleepOnFold()` -- the device always goes to sleep when folded

`LogicalDisplayMapper` consults these predicates during a fold transition
to decide whether folding should send the device to sleep.

---

## 24.6 Display Cutout and Rounded Corners

### 24.6.1 DisplayCutout: Modelling Non-Rectangular Screens

`DisplayCutout` represents the area of the display that is not functional
for displaying content -- typically a notch, hole-punch camera, or dynamic
island. It is immutable and carried through the system as part of
`DisplayInfo` and `WindowInsets`.

```java
// frameworks/base/core/java/android/view/DisplayCutout.java
public final class DisplayCutout {
    private final Rect mSafeInsets;
    private final Insets mWaterfallInsets;
    private final Bounds mBounds;  // Helper holding one rect per side
                                   // (left, top, right, bottom)
    // ...
}
```

The cutout defines:

- **Safe insets** -- the rectangular region that is guaranteed to be
  free of cutouts, expressed as insets from each edge
- **Bounding rectangles** -- the precise bounds of the cutout on each of
  the four sides
- **Waterfall insets** -- for curved-edge (waterfall) displays, the insets
  where the display curves away from the flat plane

### 24.6.2 CutoutSpecification: Configuration DSL

The cutout shape is defined in the device overlay resource
`R.string.config_mainBuiltInDisplayCutout` using a custom specification
language parsed by `CutoutSpecification`:

```java
// frameworks/base/core/java/android/view/CutoutSpecification.java
```

The specification supports SVG-like path commands (M, L, C, Q, Z, etc.)
that define the cutout shape relative to the display dimensions. The
parser handles:

- **`@dp` suffix**: Values in density-independent pixels
- **`@bottom`, `@right`, `@center_vertical`**: Positioning shortcuts
- **`@left` keyword**: Binds the path to the left side of the display

A typical specification for a centered punch-hole camera:

```
M 0,0
L -24,0
C -24,0 -24,24 0,24
L 0,48
C 0,48 24,48 24,24
L 24,0
C 24,0 0,0 0,0
@dp
```

Horizontal centring needs no marker -- it is the default when neither
`@left` nor `@right` is given.

### 24.6.3 Cutout Modes

Apps declare their cutout handling preference via
`WindowManager.LayoutParams.layoutInDisplayCutoutMode`:

| Mode | Constant | Behavior |
|------|----------|----------|
| `LAYOUT_IN_DISPLAY_CUTOUT_MODE_DEFAULT` | 0 | Non-fullscreen window may extend into a top-edge cutout in portrait; laid out clear of the cutout when fullscreen or in landscape |
| `LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES` | 1 | Content extends into cutout on short edges |
| `LAYOUT_IN_DISPLAY_CUTOUT_MODE_NEVER` | 2 | Content never extends into cutout area |
| `LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS` | 3 | Content always extends into cutout area |

The modes are evaluated in `WindowLayout.computeFrames()`
(`frameworks/base/core/java/android/view/WindowLayout.java`), which is
shared by the window manager and the client-side layout path. For
`ALWAYS`, the window receives the full display area; for `NEVER`, the
window is inset by the cutout safe insets.

### 24.6.4 WmDisplayCutout

`WmDisplayCutout`
(`frameworks/base/services/core/java/com/android/server/wm/utils/WmDisplayCutout.java`)
is a small window-manager-internal wrapper that pairs a `DisplayCutout`
with the display frame size. Because it tracks the size alongside the
cutout, the safe insets can be (re)calculated whenever the frame changes,
via its `computeSafeInsets()` factory:

```mermaid
graph LR
    DC2["DisplayCutout<br/>(cutout bounds)"] --> WDC["WmDisplayCutout"]
    FS["Display frame size<br/>(width x height)"] --> WDC
    WDC --> SI["computeSafeInsets()<br/>(recalculated safe insets)"]
```

### 24.6.5 RoundedCorners and DisplayShape

Modern displays have rounded corners that must be accounted for in layout:

- **`RoundedCorners`** describes the radius of each corner (top-left,
  top-right, bottom-left, bottom-right). Apps access this through
  `WindowInsets.getRoundedCorner()`.

- **`DisplayShape`** provides the full outline path of the display,
  accounting for both cutouts and rounded corners. This is used by
  SystemUI to draw decorations that precisely follow the display edge.

- **`PrivacyIndicatorBounds`** defines the region reserved for privacy
  indicators (camera, microphone) that may overlap with the cutout area.

The Shell's `WindowDecoration` classes
(`frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/windowdecor/`)
receive the display corner radius so that window decorations (caption bars
in freeform mode) can match it.

### 24.6.6 Cutout Rotation

When the display rotates, the cutout must rotate with it. The
`DisplayCutout` class provides rotation through `CutoutPathParserInfo`:

```java
// frameworks/base/core/java/android/view/DisplayCutout.java
public static class CutoutPathParserInfo {
    private final int mDisplayWidth;
    private final int mDisplayHeight;
    private final int mPhysicalDisplayWidth;
    private final int mPhysicalDisplayHeight;
    private final float mDensity;
    private final String mCutoutSpec;
    private final @Rotation int mRotation;
    private final float mScale;
    private final float mPhysicalPixelDisplaySizeRatio;
    // ...
}
```

The path is re-parsed at each rotation, with the parser applying the
rotation transform to the SVG path coordinates. The result is cached
per `(spec, width, height, density, rotation)` tuple to avoid repeated
parsing:

```java
// Static cache fields in DisplayCutout
@GuardedBy("CACHE_LOCK")
private static String sCachedSpec;
@GuardedBy("CACHE_LOCK")
private static int sCachedDisplayWidth;
@GuardedBy("CACHE_LOCK")
private static int sCachedDisplayHeight;
@GuardedBy("CACHE_LOCK")
private static float sCachedDensity;
@GuardedBy("CACHE_LOCK")
private static Pair<Path, DisplayCutout> sCachedCutout = NULL_PAIR;
```

### 24.6.7 Side Overrides

Some devices have cutouts on multiple sides (e.g., a camera notch on top
and a sensor housing on the bottom). For these devices, `DisplayCutout`
supports side overrides that remap cutout bounds to different sides:

```java
@GuardedBy("CACHE_LOCK")
private static int[] sCachedSideOverrides;
```

Side overrides allow OEMs to correct cutout positioning when the physical
cutout location does not match the default mapping assumed by the spec
parser.

### 24.6.8 Emulation Overlays

For development and testing, the cutout can be emulated on devices without
physical cutouts using Runtime Resource Overlays (RROs) in the category
`com.android.internal.display_cutout_emulation`. AOSP includes several
emulation overlays (tall cutout, wide cutout, corner cutout, double cutout)
that can be enabled through:

```shell
cmd overlay enable com.android.internal.display.cutout.emulation.tall
```

---

## 24.7 SurfaceFlinger Composition

### 24.7.1 Architecture Overview

SurfaceFlinger is Android's native display compositor. It runs as a
standalone service (`/system/bin/surfaceflinger`) and is responsible for
collecting graphical layers from all applications and compositing them
into the final display output.

The composition architecture has undergone a significant "front-end
refactor" that separated layer state management from the composition
pipeline:

```mermaid
graph TD
    subgraph "Front-End (New)"
        TH["TransactionHandler<br/>(receives SurfaceControl.Transaction)"]
        LLM["LayerLifecycleManager<br/>(layer creation/destruction)"]
        LH["LayerHierarchy<br/>(parent-child tree)"]
        LSB["LayerSnapshotBuilder<br/>(immutable snapshots)"]
    end

    subgraph "Composition Engine"
        CE3["CompositionEngine::present()"]
        OUT["Output<br/>(per-display)"]
        OL["OutputLayer<br/>(per-layer-per-display)"]
        RS["RenderSurface<br/>(framebuffer)"]
    end

    subgraph "Hardware"
        HWC2["HWComposer"]
        RE["RenderEngine<br/>(GPU fallback)"]
    end

    TH --> LLM
    LLM --> LH
    LH --> LSB
    LSB -->|"LayerSnapshots"| CE3
    CE3 --> OUT
    OUT --> OL
    OUT --> RS
    OL --> HWC2
    OL --> RE
```

### 24.7.2 LayerLifecycleManager

`LayerLifecycleManager` owns the collection of `RequestedLayerState`
objects and manages their lifecycle:

```cpp
// frameworks/native/services/surfaceflinger/FrontEnd/LayerLifecycleManager.h
class LayerLifecycleManager {
public:
    void addLayers(std::vector<std::unique_ptr<RequestedLayerState>>);
    void applyTransactions(const std::vector<QueuedTransactionState>&,
                           bool ignoreUnknownLayers = false);
    void onHandlesDestroyed(
            const std::vector<std::pair<uint32_t, std::string>>&,
            bool ignoreUnknownHandles = false);
    void commitChanges();
    // ...
};
```

The lifecycle model is straightforward:

1. **addLayers** -- New layers are added with their initial
   `RequestedLayerState`.
2. **applyTransactions** -- Queued transactions update layer properties
   (position, size, buffer, alpha, etc.).
3. **onHandlesDestroyed** -- When a client releases its layer handle,
   the manager marks the layer for destruction. Layers without a parent
   and without a handle are destroyed on `commitChanges()`.
4. **commitChanges** -- Invokes `ILifecycleListener` callbacks
   (`onLayerAdded`, `onLayerDestroyed`) and clears change flags.

The manager tracks changes through `ftl::Flags<RequestedLayerState::Changes>`
that accumulate between commits, enabling the snapshot builder to perform
incremental updates.

### 24.7.3 LayerSnapshotBuilder

`LayerSnapshotBuilder` walks the `LayerHierarchy` tree and produces an
ordered list of `LayerSnapshot` objects suitable for `CompositionEngine`:

```cpp
// frameworks/native/services/surfaceflinger/FrontEnd/LayerSnapshotBuilder.h
class LayerSnapshotBuilder {
public:
    void update(const Args&);
    std::vector<std::unique_ptr<LayerSnapshot>>& getSnapshots();
    void forEachVisibleSnapshot(const ConstVisitor& visitor) const;
    // ...
};
```

The builder implements two update paths:

- **Fast path** (`tryFastUpdate`): When only buffer updates have occurred
  (no hierarchy or geometry changes), the builder can update snapshots
  in-place without re-walking the tree.
- **Full update** (`updateSnapshots`): Re-walks the hierarchy, updating
  inherited properties (visibility, alpha, color transform, crop) from
  parent to child.

Snapshots are rebuilt or merged in place on each commit (the fast path
calls `snapshot->merge(...)` on existing snapshot objects). The
composition pipeline only reads them after the front-end update completes.
So it still sees a consistent view of layer state without holding locks.

### 24.7.4 CompositionEngine

`CompositionEngine` orchestrates the actual composition:

```cpp
// frameworks/native/services/surfaceflinger/CompositionEngine/include/
//     compositionengine/CompositionEngine.h
class CompositionEngine {
public:
    virtual std::shared_ptr<Display> createDisplay(const DisplayCreationArgs&) = 0;
    virtual void present(CompositionRefreshArgs&) = 0;
    virtual void preComposition(CompositionRefreshArgs&) = 0;
    virtual void postComposition(CompositionRefreshArgs&) = 0;
    virtual HWComposer& getHwComposer() const = 0;
    virtual renderengine::RenderEngine& getRenderEngine() const = 0;
};
```

The composition cycle:

```mermaid
sequenceDiagram
    participant S as Scheduler
    participant SF2 as SurfaceFlinger
    participant CE4 as CompositionEngine
    participant OUT2 as Output (per display)
    participant HWC3 as HWComposer
    participant RE2 as RenderEngine

    S->>SF2: VSYNC callback
    SF2->>SF2: Collect transactions
    SF2->>SF2: Build LayerSnapshots
    SF2->>CE4: present(refreshArgs)
    CE4->>CE4: preComposition (release fences)
    CE4->>OUT2: prepare() - assign layers to HWC
    OUT2->>HWC3: validate()
    HWC3-->>OUT2: composition strategy
    alt Client composition needed
        OUT2->>RE2: drawLayers()
        RE2-->>OUT2: client target buffer
    end
    OUT2->>HWC3: presentDisplay()
    HWC3-->>OUT2: present fence
    CE4->>CE4: postComposition (resolve fences)
```

### 24.7.5 HWComposer Validation

The Hardware Composer (HWC) HAL determines which layers can be handled by
dedicated overlay hardware and which must be composited by the GPU. The
validation cycle:

1. **prepare/validate**: SurfaceFlinger sends all layers to HWC.
2. **HWC returns per-layer composition type**:
   - `DEVICE` -- HWC handles this layer directly (DMA overlay plane)
   - `CLIENT` -- SurfaceFlinger must render this layer via GPU
   - `SIDEBAND` -- Sideband stream (e.g., hardware video decoder)
   - `CURSOR` -- Cursor overlay plane
3. **acceptChanges**: SurfaceFlinger accepts HWC's decisions.
4. **Client composition**: Layers marked `CLIENT` are drawn by
   `RenderEngine` into the client target buffer.
5. **presentDisplay**: HWC composites all planes and presents.

This two-pass strategy minimizes GPU usage -- on capable hardware, many or
all layers can be handled by overlay planes, saving power and reducing
latency.

### 24.7.6 RequestedLayerState and Change Tracking

Each layer's state is captured in a `RequestedLayerState` that mirrors
the properties set through `SurfaceControl.Transaction`:

```mermaid
classDiagram
    class RequestedLayerState {
        +id: uint32_t
        +name: string
        +parentId: uint32_t
        +relativeParentId: uint32_t
        +z: int32_t
        +x: float
        +y: float
        +getBufferSize() Rect
        +crop: Rect
        +alpha: float
        +color: half4
        +flags: uint32_t
        +transform: uint32_t
        +cornerRadius: float
        +backgroundBlurRadius: int
        +changes: Flags~Changes~
    }

    class Changes {
        <<flags>>
        Created
        Destroyed
        Hierarchy
        Geometry
        Content
        AffectsChildren
        FrameRate
        Visibility
        Buffer
    }

    RequestedLayerState --> Changes
```

The `Changes` flags are critical for the snapshot builder's incremental
update path. When only `Buffer` has changed (no geometry, hierarchy, or
visibility changes), the fast path can update just the buffer reference
in existing snapshots. It does not re-walk the hierarchy tree. The flags shown
above are illustrative, not exhaustive. The full `enum class Changes` in
`frameworks/native/services/surfaceflinger/FrontEnd/RequestedLayerState.h`
also covers `Input`, `Z`, `Mirror`, `Parent`, `RelativeParent`, `Metadata`,
`SidebandStream`, `Animation`, `BufferSize`, `GameMode`, and `PostProcess`.
That last flag is new in the Android 17 cycle, and the per-layer LUT and
picture-profile work uses it (see Section 24.13).

### 24.7.7 LayerHierarchy: Parent-Child Tree

`LayerHierarchy` builds an ordered tree from `RequestedLayerState` objects:

```mermaid
graph TD
    ROOT["Root"]
    ROOT --> D0["Display 0 Root"]
    D0 --> APP1["App Layer (z=0)"]
    D0 --> APP2["App Layer (z=1)"]
    D0 --> SYS["System Overlay (z=100)"]
    APP1 --> CHILD1["Child Surface (z=0)"]
    APP1 --> CHILD2["Child Surface (z=1)"]
    APP2 --> REL["Relative Layer<br/>(relativeParent=SYS)"]
```

The hierarchy handles:

- **Z-ordering**: Children sorted by Z within their parent
- **Relative layers**: Layers positioned relative to a non-parent layer
  (used for PopupWindows, tooltips)
- **Mirror layers**: Layers that reference another layer's subtree for
  display mirroring
- **Cycle detection**: while building the hierarchy, a detected relative-Z
  loop is broken by calling `LayerLifecycleManager::fixRelativeZLoop()` (the
  method lives on `LayerLifecycleManager` and is invoked from
  `LayerHierarchy.cpp`)

### 24.7.8 LayerSnapshot Properties

Each `LayerSnapshot` computed by the builder contains:

- Resolved geometry (combined transform, crop, and position from all ancestors)
- Resolved visibility (taking parent alpha, flags, and crop into account)
- Resolved color transform (combined from all ancestors)
- Buffer reference and acquisition fence
- Shadow settings
- Per-layer color space
- Rounded corner radius (combining layer's own radius with parent's)
- Composition type hint

The snapshots are sorted in Z-order and filtered for visibility before
being passed to `CompositionEngine`.

### 24.7.9 Output and OutputLayer

For each display, `CompositionEngine` creates an `Output` that manages:

- The display's `RenderSurface` (framebuffer or virtual display surface)
- The `DisplayColorProfile` (native gamut, HDR capabilities)
- A list of `OutputLayer` objects (one per visible layer on this display)

`OutputLayer` tracks per-display composition state:

- The HWC composition type (`DEVICE`, `CLIENT`, `CURSOR`)
- The display-local geometry (after display projection)
- The buffer handle and fence for this output
- Whether the layer needs sRGB-to-display-gamut conversion

### 24.7.10 Performance: GPU vs HWC Composition

The choice between GPU and HWC composition has significant power and
latency implications:

| Aspect | HWC (Overlay) | GPU (Client) |
|--------|--------------|--------------|
| Power | Low (DMA from buffer) | High (shader execution) |
| Latency | 1 VSYNC | 1-2 VSYNC (GPU + present) |
| Capacity | Limited planes (4-8) | Unlimited |
| Transforms | Limited (scale, rotate, crop) | Arbitrary |
| Blending | Limited modes | Full shader support |
| Per-pixel alpha | Sometimes | Always |

The HWC validation determines the optimal split. Modern SoCs expose 4-8
overlay planes, each capable of scan-out from a different buffer. Layers
that exceed the hardware capacity, or that require unsupported transforms
(e.g., complex blur), fall back to GPU composition.

---

## 24.8 BufferQueue and BLASTBufferQueue

### 24.8.1 BufferQueue: The Producer-Consumer Model

`BufferQueue` is the fundamental data structure for passing graphical
buffers between producers (apps, camera, video decoder) and consumers
(SurfaceFlinger, ImageReader, video encoder). It implements a slot-based
buffer pool:

```mermaid
stateDiagram-v2
    [*] --> FREE : Allocated
    FREE --> DEQUEUED : dequeueBuffer
    DEQUEUED --> QUEUED : queueBuffer
    DEQUEUED --> FREE : cancelBuffer
    QUEUED --> ACQUIRED : acquireBuffer
    ACQUIRED --> FREE : releaseBuffer
```

Each BufferQueue has a fixed number of slots (typically 3 for triple
buffering). The states:

| State | Owner | Description |
|-------|-------|-------------|
| `FREE` | BufferQueue | Available for producer to dequeue |
| `DEQUEUED` | Producer | Producer is rendering into this buffer |
| `QUEUED` | BufferQueue | Waiting for consumer to acquire |
| `ACQUIRED` | Consumer | Consumer is reading/compositing this buffer |

### 24.8.2 Triple Buffering

Android uses triple buffering by default. The display scans out buffer A
and SurfaceFlinger composites buffer B. At the same time, the application
can render into buffer C. This pipeline maximizes throughput at the cost
of one additional frame of latency:

```mermaid
gantt
    title Triple Buffering Pipeline
    dateFormat X
    axisFormat %s

    section Display
    Buffer A scanout    :a1, 0, 16
    Buffer B scanout    :b1, 16, 32
    Buffer C scanout    :c1, 32, 48

    section SurfaceFlinger
    Compose B           :sf1, 0, 16
    Compose C           :sf2, 16, 32
    Compose A           :sf3, 32, 48

    section App
    Render C            :app1, 0, 16
    Render A            :app2, 16, 32
    Render B            :app3, 32, 48
```

The buffer count can be adjusted. Double buffering reduces latency but
risks frame drops when rendering takes longer than one VSYNC period.

### 24.8.3 BLASTBufferQueue: Transaction-Based Delivery

`BLASTBufferQueue` (BLAST -- "Buffer as LayerState") replaced the legacy
`BufferLayer` approach of having SurfaceFlinger directly acquire buffers.
Instead, the client acquires buffers from the `BufferItemConsumer` and
delivers them to SurfaceFlinger through `SurfaceControl.Transaction`:

```mermaid
sequenceDiagram
    participant App as Application
    participant BBQ2 as BLASTBufferQueue
    participant BIC as BLASTBufferItemConsumer
    participant SC as SurfaceComposerClient
    participant SF3 as SurfaceFlinger

    App->>BBQ2: Surface.lockCanvas() / EGL swap
    BBQ2->>BBQ2: dequeueBuffer() from IGraphicBufferProducer
    App->>App: Render content
    App->>BBQ2: queueBuffer()
    BIC->>BBQ2: onFrameAvailable()
    BBQ2->>BIC: acquireBuffer()
    BBQ2->>SC: Transaction.setBuffer(surfaceControl, buffer)
    BBQ2->>SC: Transaction.setBufferCrop(...)
    BBQ2->>SC: Transaction.apply()
    SC->>SF3: Binder call with transaction
    SF3->>SF3: Apply in next composition cycle
    SF3-->>BBQ2: transactionCallback (latch time, present fence)
    BBQ2->>BIC: releaseBuffer (with release fence)
```

Key advantages of BLAST:

1. **Atomic updates**: Buffer submission is bundled with geometry changes
   (position, crop, matrix) in a single transaction, eliminating tearing
   between buffer content and window position.
2. **Client-side control**: The client decides when to submit buffers,
   enabling synchronization with other operations (e.g., `SyncGroup`).
3. **Fence management**: Release fences flow back through transaction
   callbacks, and the `ReleaseBufferCallback` ensures proper fence
   propagation.

### 24.8.4 BLASTBufferQueue Internals

The `BLASTBufferQueue` class manages several maps:

```cpp
// frameworks/native/libs/gui/include/gui/BLASTBufferQueue.h
class BLASTBufferQueue : public ConsumerBase::FrameAvailableListener {
    sp<IGraphicBufferProducer> mProducer;
    sp<IGraphicBufferConsumer> mConsumer;
    sp<BLASTBufferItemConsumer> mBufferItemConsumer;
    // Submitted buffers awaiting release
    // Size hint: kSubmittedBuffersMapSizeHint = 8
    ftl::SmallMap<...> mSubmitted;
    // Dequeue timestamps for frame timing
    // Size hint: kDequeueTimestampsMapSizeHint = 32
    ftl::SmallMap<...> mDequeueTimestamps;
};
```

The actual `BLASTBufferItemConsumer` instance is held in `mBufferItemConsumer`;
`mConsumer` is the plain `IGraphicBufferConsumer` side of the underlying
BufferQueue.

The `syncNextTransaction()` method allows callers to intercept the next
transaction before it is applied, enabling operations like
`ViewRootImpl`'s synchronized buffer submission during `relayout`.
`mergeWithNextTransaction()` allows merging additional transaction
operations (e.g., position changes) with the next buffer submission.

### 24.8.5 Frame Timestamps

`BLASTBufferItemConsumer` extends `BufferItemConsumer` with frame event
history tracking. The `updateFrameTimestamps()` method records:

- Refresh start time
- GPU composition done fence
- Present fence
- Previous release fence
- Compositor timing
- Latch time
- Dequeue ready time

These timestamps flow back to the application through
`FrameEventHistoryDelta` for `EGL_ANDROID_get_frame_timestamps` and
`Choreographer.FrameInfo`.

### 24.8.6 Fence Synchronization

The buffer pipeline uses fence objects (backed by Linux sync files) to
synchronize access between CPU, GPU, and display hardware:

```mermaid
sequenceDiagram
    participant App4 as Application (CPU)
    participant GPU as GPU
    participant BBQ3 as BLASTBufferQueue
    participant SF8 as SurfaceFlinger
    participant HWC4 as HWComposer

    App4->>GPU: Submit draw commands
    GPU-->>BBQ3: Acquire fence (GPU will signal when done)
    BBQ3->>SF8: Transaction with buffer + acquire fence
    SF8->>SF8: Wait for acquire fence before compositing
    SF8->>HWC4: presentDisplay()
    HWC4-->>SF8: Present fence (display will signal when scanout starts)
    SF8->>BBQ3: Release callback with release fence
    BBQ3->>App4: Buffer released, safe to draw again
    Note over App4: Wait for release fence before<br/>dequeuing same buffer
```

Three types of fences:

- **Acquire fence**: Signaled when the GPU finishes rendering. SurfaceFlinger
  must wait for this before reading the buffer.
- **Release fence**: Signaled when SurfaceFlinger/HWC is done with the
  buffer. The producer must wait for this before reusing the buffer.
- **Present fence**: Signaled when the composed frame starts scanning out
  on the display. Used for frame timing measurements.

### 24.8.7 Gralloc Buffer Allocation

Buffer memory is allocated through the Gralloc HAL (Graphics Allocator).
The HAL returns `GraphicBuffer` objects backed by hardware-specific memory
(contiguous DRAM for HWC scanout, tiled memory for GPU, etc.).

The `IGraphicBufferProducer` and `IGraphicBufferConsumer` interfaces use
Binder to share `GraphicBuffer` handles between producer and consumer
processes. The actual buffer memory is shared via file descriptors (dmabuf),
so both processes map the same physical memory.

### 24.8.8 The BLAST Migration Story

Before BLAST, SurfaceFlinger directly acquired buffers from the
BufferQueue on its own timeline. This created synchronization problems:

1. **Buffer-geometry desync**: An app could queue a buffer at size 800x600
   while simultaneously requesting a window resize to 1024x768. The buffer
   and the window geometry would be applied in different SurfaceFlinger
   frames, causing visible tearing.

2. **No atomic updates**: Multiple related changes (buffer + position +
   crop + alpha) could not be applied atomically.

3. **Consumer-side latency**: SurfaceFlinger had to poll each BufferQueue
   for new buffers, adding latency.

BLAST solved all three by moving buffer acquisition to the client side
and bundling buffer submission with geometry changes in a single
`SurfaceControl.Transaction`. The migration was gradual. At first, the
`use_blast_adapter_sv` global setting and the
`debug.sf.enable_blast_adapter` system property gated it. Both are since
removed, and BLAST is now the only supported path.

### 24.8.9 SyncGroup and Cross-Surface Synchronization

`BLASTBufferQueue.syncNextTransaction()` supports cross-surface
synchronization. `SurfaceView` calls it directly on its own
`BLASTBufferQueue`. `ViewRootImpl` reaches it indirectly through
`HardwareRenderer.SyncInterface.syncNextTransaction(...)` and merges the
captured buffer transaction into a `SurfaceSyncGroup`. This group
coordinates when the group of changes becomes visible:

```java
// In SurfaceView
mBlastBufferQueue.syncNextTransaction(transaction -> {
    // Merge the buffer transaction into the sync group
    surfaceSyncGroup.addTransaction(transaction);
    surfaceSyncGroup.markSyncReady();
});
```

This ensures that the new buffer and the new window bounds appear in
the same SurfaceFlinger frame, eliminating flicker during resizes.

### 24.8.10 Remote BLASTBufferQueue Handoff

Behind `com.android.graphics.libgui.flags.use_blast_buffer_queue_aidl` and
`use_remote_blast_buffer_queue`
(`frameworks/native/libs/gui/libgui_flags.aconfig:171-183`, checked in
`frameworks/native/libs/gui/Surface.cpp:220-222`), `libgui` exposes
`IBLASTBufferQueue`
(`frameworks/native/libs/gui/aidl/android/gui/IBLASTBufferQueue.aidl:35-75`).
It lets a `SurfaceView` producer such as `cameraserver` submit buffers
directly to SurfaceFlinger instead of routing frames through the app process.

Calling `setRemote()` installs the remote `IBLASTBufferQueue` and returns a
`BLASTBufferQueueState` snapshot to synchronize queue state atomically. Calling
`clearRemote()` hands control back to the host queue. While a remote queue is
active, `getSurfaceForPixelCopy()` gives the host access to the remote
`BufferQueue` for frame capture.

---

## 24.9 Virtual Display and Mirroring

### 24.9.1 Creating Virtual Displays

Virtual displays enable rendering into an off-screen surface for screen
recording, presentation, Miracast, and the Virtual Device Framework.
They are created through `DisplayManager.createVirtualDisplay()`, which
calls into `DisplayManagerService`:

```mermaid
sequenceDiagram
    participant App2 as Application
    participant DM2 as DisplayManager
    participant DMS4 as DisplayManagerService
    participant VDA as VirtualDisplayAdapter
    participant SF4 as SurfaceFlinger

    App2->>DM2: createVirtualDisplay(config)
    DM2->>DMS4: createVirtualDisplay(config, callback)
    DMS4->>DMS4: Permission checks
    DMS4->>VDA: createVirtualDisplayLocked(callback, config, ...)
    VDA->>SF4: DisplayControl.createVirtualDisplay(name, secure, ...)
    SF4-->>VDA: Display token
    VDA->>VDA: Create VirtualDisplayDevice
    VDA->>DMS4: sendDisplayDeviceEventLocked(ADDED)
    DMS4-->>App2: displayId
```

### 24.9.2 Virtual Display Flags

`VirtualDisplayConfig` supports a rich set of flags that control behavior:

| Flag | Description |
|------|-------------|
| `VIRTUAL_DISPLAY_FLAG_PUBLIC` | Display visible to all apps |
| `VIRTUAL_DISPLAY_FLAG_PRESENTATION` | Suitable for Presentation API |
| `VIRTUAL_DISPLAY_FLAG_SECURE` | Content protected; requires CAPTURE_SECURE_VIDEO_OUTPUT |
| `VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY` | Never mirrors; only shows own content |
| `VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR` | Mirrors default display when no content |
| `VIRTUAL_DISPLAY_FLAG_OWN_DISPLAY_GROUP` | Own DisplayGroup for power management |
| `VIRTUAL_DISPLAY_FLAG_DEVICE_DISPLAY_GROUP` | Places the display in the DisplayGroup of its associated virtual device instead of the default DisplayGroup |
| `VIRTUAL_DISPLAY_FLAG_OWN_FOCUS` | Manages its own focus chain |
| `VIRTUAL_DISPLAY_FLAG_SHOULD_SHOW_SYSTEM_DECORATIONS` | StatusBar, NavBar on this display |
| `VIRTUAL_DISPLAY_FLAG_TRUSTED` | System-trusted display (requires INTERNAL_SYSTEM_WINDOW) |
| `VIRTUAL_DISPLAY_FLAG_ALWAYS_UNLOCKED` | Bypass keyguard on this display |
| `VIRTUAL_DISPLAY_FLAG_STEAL_TOP_FOCUS_DISABLED` | Do not steal focus from other displays |

### 24.9.3 VirtualDisplaySurface and Three-BQ Routing

For virtual displays that mirror or compose content, the `VirtualDisplaySurface`
manages a three-BufferQueue routing system within SurfaceFlinger:

```mermaid
graph LR
    subgraph "Producers"
        SF5["SurfaceFlinger<br/>(GPU / client composition)"]
        HWC5["Hardware Composer"]
    end

    subgraph "VirtualDisplaySurface"
        RBQ["Render BQ<br/>(GPU composition target)"]
        OBQ["Output BQ<br/>(HWC output buffers)"]
        VDS["Routing Logic"]
        SINK["Sink BQ<br/>(to consumer)"]
    end

    subgraph "Consumer Side"
        ENC["MediaCodec / Consumer"]
    end

    SF5 -->|"client composition target"| RBQ
    HWC5 -->|"output buffer"| OBQ
    RBQ --> VDS
    OBQ --> VDS
    VDS -->|"routed buffer"| SINK
    SINK --> ENC
```

`VirtualDisplaySurface.h` names three queues.
The **Sink BQ** is the surface the application provided at creation time.
Composed buffers are ultimately delivered there.
The **Render BQ** is the surface handed to the composition engine as the GPU
rendering target. The **Output BQ** supplies buffers for HWC output. The routing logic handles three
cases:

1. **GPU composition only**: The GPU-composed output is taken out of the
   render BQ and queued to the sink BQ.
2. **HWC composition only**: HWC needs an output buffer for `advanceFrame`.
   The surface reuses a dequeued sink buffer when possible. Otherwise it
   dequeues one from the output BQ. Then it queues the result to the sink.
3. **Mixed**: GPU composes client layers into the render BQ. That buffer is
   handed to HWC as the client target. HWC composites everything into
   an output buffer (from the sink or output BQ). That buffer is sent to
   the sink.

`SinkSurfaceHelper` manages the sink-side BufferQueue, handling buffer
allocation, format negotiation, and fence synchronization with the
consumer.

### 24.9.4 Display Mirroring with Mirror Layers

Display mirroring in SurfaceFlinger is implemented through mirror layers.
When a virtual display mirrors another display, SurfaceFlinger creates a
mirror layer that references the source display's layer stack:

```mermaid
graph TD
    subgraph "Source Display (ID=0)"
        LS0["LayerStack 0"]
        L1["App Layer"]
        L2["StatusBar Layer"]
        L3["NavBar Layer"]
    end

    subgraph "SurfaceFlinger"
        ML["Mirror Layer<br/>(references LayerStack 0)"]
    end

    subgraph "Virtual Display (ID=2)"
        LS2["LayerStack 2"]
        ML2["Mirror of LayerStack 0"]
    end

    LS0 --> L1
    LS0 --> L2
    LS0 --> L3
    L1 -.->|"mirrored"| ML
    L2 -.->|"mirrored"| ML
    L3 -.->|"mirrored"| ML
    ML --> ML2
    ML2 --> LS2
```

`LayerLifecycleManager` manages mirror layer references when layer hierarchy
changes occur. Its public entry point is `updateDisplayMirrors()`, which
delegates to the private `updateDisplayMirrorLayers()` helper
(`frameworks/native/services/surfaceflinger/FrontEnd/LayerLifecycleManager.h`).

### 24.9.5 MediaProjection Integration

`MediaProjection` is the framework API for screen capture and recording.
It creates a virtual display with the `AUTO_MIRROR` flag and routes the
output to a `MediaCodec` encoder or `ImageReader`:

```mermaid
sequenceDiagram
    participant App3 as Screen Recorder
    participant MP as MediaProjectionManager
    participant DMS5 as DisplayManagerService
    participant CR as ContentRecorder
    participant VD as Virtual Display

    App3->>MP: getMediaProjection(resultCode, data)
    MP-->>App3: MediaProjection token
    App3->>DMS5: createVirtualDisplay(surface, AUTO_MIRROR)
    DMS5->>VD: Create virtual display
    DMS5->>CR: setContentRecordingSession(session)
    CR->>CR: Start mirroring source display
    Note over VD: Mirrors default display content<br/>to the virtual display surface
    App3->>App3: Read from Surface via MediaCodec
```

`ContentRecorder` in `WindowManagerService` manages the ongoing recording
session, handling display changes, rotation, and the `FLAG_SECURE`
exclusion (secure windows appear black in the recording).

### 24.9.6 Virtual Device Framework Integration

The Virtual Device Framework (VDF) extends virtual displays with full
device semantics. A `VirtualDeviceImpl` manages:

- One or more virtual displays
- Virtual input devices (keyboard, mouse, touchscreen)
- Virtual audio devices
- Window policy controllers

`DisplayWindowPolicyController` (stored in DMS's
`mDisplayWindowPolicyControllers`) enforces per-display window policies.
These policies decide which apps can run, whether the keyguard is shown,
and whether activities can be launched on the virtual display.

```java
// DisplayManagerService.java
final SparseArray<Pair<IVirtualDevice, DisplayWindowPolicyController>>
        mDisplayWindowPolicyControllers = new SparseArray<>();
```

When `virtual_displays_connected_displays_in_dms` and
`virtual_displays_support_desktop_mode` are enabled, virtual displays that
support content-mode switching bypass `VIRTUAL_DISPLAY_FLAG_DEVICE_DISPLAY_GROUP`
in `DisplayManagerService` (`DisplayManagerService.java:2295-2297`; see
Section 24.12.4).

### 24.9.7 WifiDisplayAdapter and Miracast

`WifiDisplayAdapter` manages Wi-Fi Display (Miracast) connections:

```mermaid
sequenceDiagram
    participant User as User
    participant DMS7 as DisplayManagerService
    participant WDA as WifiDisplayAdapter
    participant WDC as WifiDisplayController
    participant Sink as Miracast Sink

    User->>DMS7: Connect to WFD display
    DMS7->>WDA: requestConnectLocked(address)
    WDA->>WDC: requestConnect(address)
    WDC->>Sink: RTSP negotiation
    Sink-->>WDC: Connected
    WDC->>WDA: Create WifiDisplayDevice
    WDA->>DMS7: sendDisplayDeviceEventLocked(ADDED)
    DMS7->>DMS7: Create LogicalDisplay
    Note over DMS7: Virtual display mirrors<br/>default display to WFD sink
```

The WFD connection uses RTSP for session management and RTP for video
stream delivery. The video is captured through the standard virtual
display surface and encoded in H.264.

### 24.9.8 OverlayDisplayAdapter for Development

`OverlayDisplayAdapter` creates overlay displays from the
`Settings.Global.OVERLAY_DISPLAY_DEVICES` setting:

```shell
settings put global overlay_display_devices "1920x1080/320"
```

This creates a virtual display that appears as a window on the primary
display. It is invaluable for multi-display development without physical
hardware. The format supports multiple displays separated by semicolons:

```shell
settings put global overlay_display_devices "1920x1080/320;1280x720/240"
```

### 24.9.9 External Display Policy

`ExternalDisplayPolicy` manages the behavior when external displays
are connected (via HDMI, USB-C, DisplayPort). It coordinates with
`DisplayManagerService` to:

- Determine whether to mirror or extend
- Apply user preferences for the display
- Handle the `DEVELOPMENT_FORCE_DESKTOP_MODE_ON_EXTERNAL_DISPLAYS`
  setting
- Manage `ExternalDisplayStatsService` for tracking external display
  usage telemetry

---

## 24.10 Display Color Management

### 24.10.1 ColorDisplayService

`ColorDisplayService` manages all display color transforms through a
priority-ordered pipeline of `TintController` instances:

```java
// frameworks/base/services/core/java/com/android/server/display/color/
//     ColorDisplayService.java
public final class ColorDisplayService extends SystemService {
    // ...
}
```

The color-mode constants themselves are declared on the public-facing
`android.hardware.display.ColorDisplayManager`
(`frameworks/base/core/java/android/hardware/display/ColorDisplayManager.java`)
and imported by the service:

```java
public static final int COLOR_MODE_NATURAL = 0;
public static final int COLOR_MODE_BOOSTED = 1;
public static final int COLOR_MODE_SATURATED = 2;
public static final int COLOR_MODE_AUTOMATIC = 3;
```

### 24.10.2 TintController Hierarchy

Each display-wide color transformation is implemented as a
`TintController` subclass. Per-app saturation is handled separately by
`AppSaturationController`, a standalone collaborator of
`ColorDisplayService` that is not part of the `TintController` hierarchy:

```mermaid
classDiagram
    class TintController {
        <<abstract>>
        +getMatrix(): float[]
        +setMatrix(int cct)
        +isActivated(): boolean
    }

    class NightDisplayTintController {
        -mMatrix: float[16]
        +Night Display (warm tint)
    }

    class ColorTemperatureTintController {
        <<abstract>>
        +getAppliedCct()
        +setAppliedCct(int cct)
        +computeMatrixForCct(int cct)
        +getEvaluator(): CctEvaluator
    }

    class DisplayWhiteBalanceTintController {
        -mCurrentColorTemperature
        +Ambient white balance
    }

    class GlobalSaturationTintController {
        -mMatrixGlobalSaturation: float[16]
        +Display saturation level
    }

    class ColorFilterTintController {
        -mMatrix: float[16]
        +getLuminance()
        +Accessibility color filter
    }

    class ReduceBrightColorsTintController {
        -mMatrix: float[16]
        +Reduce bright colors (a11y)
    }

    class AppSaturationController {
        -mAppsMap: SparseArray
        +Per-app saturation (a11y)
    }

    TintController <|-- NightDisplayTintController
    TintController <|-- ColorTemperatureTintController
    ColorTemperatureTintController <|-- DisplayWhiteBalanceTintController
    TintController <|-- GlobalSaturationTintController
    TintController <|-- ColorFilterTintController
    TintController <|-- ReduceBrightColorsTintController
    ColorDisplayService --> AppSaturationController : drives ColorTransformController callbacks
```

### 24.10.3 DisplayTransformManager: The Priority Matrix

`DisplayTransformManager` maintains a priority-ordered sparse array of
4x4 color matrices that are multiplied together and sent to SurfaceFlinger
as a single combined transform:

```java
// frameworks/base/services/core/java/com/android/server/display/color/
//     DisplayTransformManager.java
public static final int LEVEL_COLOR_MATRIX_NIGHT_DISPLAY = 100;
public static final int LEVEL_COLOR_MATRIX_DISPLAY_WHITE_BALANCE = 125;
public static final int LEVEL_COLOR_MATRIX_SATURATION = 150;
public static final int LEVEL_COLOR_MATRIX_GRAYSCALE = 200;
public static final int LEVEL_COLOR_MATRIX_COLOR_FILTER = 225;
public static final int LEVEL_COLOR_MATRIX_REDUCE_BRIGHT_COLORS = 250;
public static final int LEVEL_COLOR_MATRIX_INVERT_COLOR = 300;
```

The levels define the composition order. When multiple transforms are active
(e.g., Night Display + Grayscale), the matrices are multiplied in level
order:

```mermaid
graph LR
    ND["Night Display<br/>(level 100)"] --> WB["White Balance<br/>(level 125)"]
    WB --> SAT["Saturation<br/>(level 150)"]
    SAT --> GRAY["Grayscale<br/>(level 200)"]
    GRAY --> CF["Color Filter<br/>(level 225)"]
    CF --> RBC["Reduce Bright Colors<br/>(level 250)"]
    RBC --> INV["Invert Color<br/>(level 300)"]
    INV --> FINAL["Combined Matrix<br/>(sent to SurfaceFlinger)"]
```

The combined matrix is sent to SurfaceFlinger via Binder transaction
codes:

```java
private static final int SURFACE_FLINGER_TRANSACTION_COLOR_MATRIX = 1015;
private static final int SURFACE_FLINGER_TRANSACTION_DALTONIZER = 1014;
private static final int SURFACE_FLINGER_TRANSACTION_SATURATION = 1022;
private static final int SURFACE_FLINGER_TRANSACTION_DISPLAY_COLOR = 1023;
```

### 24.10.4 Night Display

Night Display (blue light filter) uses `NightDisplayTintController` (a
private inner class of `ColorDisplayService` extending `TintController`)
to shift the display toward warmer tones. Display White Balance uses the
abstract `ColorTemperatureTintController` base instead. Night Display supports three activation modes:

| Mode | Constant | Behavior |
|------|----------|----------|
| Disabled | `AUTO_MODE_DISABLED` | Manual on/off only |
| Custom schedule | `AUTO_MODE_CUSTOM_TIME` | User-defined start/end times |
| Twilight | `AUTO_MODE_TWILIGHT` | Automatic based on sunrise/sunset |

The twilight mode integrates with `TwilightManager`. This lets it compute the local
sunrise and sunset times, based on the device's location.

The color temperature is converted to a 4x4 matrix using a CCT (Correlated
Color Temperature) to RGB transform. The `CctEvaluator` class is a
`TypeEvaluator<Integer>` that animates between CCT values. It steps through
the range with per-range step sizes. The tint controller does the
CCT-to-matrix conversion itself, with `computeMatrixForCct()` / `setMatrix(int
cct)` and per-device color-temperature coefficients.

### 24.10.5 Display White Balance

`DisplayWhiteBalanceTintController` uses ambient light sensor data to
maintain consistent white appearance under different lighting conditions.
The `DisplayWhiteBalanceController` reads from the color temperature
sensor (or the value is derived from the ambient light sensor). It computes a
correction matrix that shifts the display white point to compensate for
ambient lighting.

### 24.10.6 SurfaceFlinger Color Pipeline

On the SurfaceFlinger side, color management involves:

1. **Per-layer color space**: Each layer declares its color space
   (sRGB, Display P3, BT.2020). SurfaceFlinger converts to the output
   color space during composition.

2. **Display color profiles**: `DisplayColorProfile` describes the
   display's native color gamut and supported HDR types.

3. **HDR handling**: HDR content (HDR10, HLG, Dolby Vision) receives
   tone-mapping through RenderEngine when the display does not natively
   support the HDR format.

4. **Color modes**: The HAL supports multiple color modes (e.g., sRGB,
   Display P3, Native) that SurfaceFlinger can switch between based on
   content requirements.

### 24.10.7 HDR Output Control

DMS provides HDR output control, allowing users to disable specific HDR
types:

```java
// DisplayManagerService.java
private int[] mUserDisabledHdrTypes = {};
private boolean mAreUserDisabledHdrTypesAllowed = true;
```

The `HdrConversionMode` controls system-wide HDR format conversion:

- **Passthrough**: HDR content sent to display as-is
- **System-selected**: System chooses optimal output format
- **Force SDR**: All content tone-mapped to SDR

### 24.10.8 Per-App Color Transforms

`AppSaturationController` applies per-app desaturation. Privileged callers
holding `CONTROL_DISPLAY_SATURATION` request reduced saturation for a
specific package via `ColorDisplayManager.setAppSaturationLevel()`.
The controller maintains a saturation level keyed by package name and
user ID:

```mermaid
graph LR
    CDM["ColorDisplayManager"] -->|"setAppSaturationLevel(packageName, level)"| ASC["AppSaturationController"]
    ASC -->|"per-layer colorTransform"| SF7["SurfaceFlinger<br/>(per-layer matrix)"]
```

Unlike the global transforms that apply to all content, per-app transforms
are applied as per-layer color matrices in SurfaceFlinger. This lets
different apps have different saturation levels simultaneously.

### 24.10.9 Daltonizer (Color Blindness Correction)

The daltonizer applies a color-correction matrix for users with color
vision deficiency. It supports three types:

- **Protanomaly** -- Red-weak
- **Deuteranomaly** -- Green-weak
- **Tritanomaly** -- Blue-weak

The correction matrix is sent to SurfaceFlinger via the
`SURFACE_FLINGER_TRANSACTION_DALTONIZER` (1014) transaction code. It
operates independently of the color matrix pipeline -- the daltonizer
is applied in SurfaceFlinger's shader as a separate transform.

### 24.10.10 Even Dimmer

"Even Dimmer" is an accessibility feature (formerly "Extra Dim") that
reduces display brightness below the minimum hardware brightness by
applying a dimming color matrix. `ReduceBrightColorsTintController`
generates a matrix that scales all color channels, while
`ColorDisplayService` caps the reduction:

```java
// frameworks/base/services/core/java/com/android/server/display/color/
//     ColorDisplayService.java
private static final int EVEN_DIMMER_MAX_PERCENT_ALLOWED = 100;
```

The percentage is set through `Settings.Secure.REDUCE_BRIGHT_COLORS_LEVEL`
and converted to a matrix with diagonal values less than 1.0. This works
in conjunction with (not instead of) the hardware brightness control,
allowing the display to appear dimmer than the backlight minimum. In Android
17 the feature has graduated. The `even_dimmer` aconfig flag was removed.
The implementation (driven by `DisplayDeviceConfig.isEvenDimmerAvailable()`
and the even-dimmer nit-to-strength mapping in `LocalDisplayAdapter`) is no
longer flag-gated.

### 24.10.11 Color Mode Selection

The user-facing "Display" settings provide color mode selection:

| Mode | Constant | Description |
|------|----------|-------------|
| Natural | `COLOR_MODE_NATURAL` (0) | Calibrated sRGB |
| Boosted | `COLOR_MODE_BOOSTED` (1) | Slightly enhanced saturation |
| Saturated | `COLOR_MODE_SATURATED` (2) | Wide gamut, vivid colors |
| Automatic | `COLOR_MODE_AUTOMATIC` (3) | Content-aware switching |

In `Automatic` mode, the system switches between sRGB and the display's
native wide gamut based on the color space of the visible content. This
is communicated to SurfaceFlinger via the `SURFACE_FLINGER_TRANSACTION_DISPLAY_COLOR` (1023) transaction code.

### 24.10.12 Accessibility Color Filter and Luminance Compensation

Android 17 r2 adds an accessibility color filter behind
`android.view.accessibility.enable_color_filter`
(`frameworks/base/core/java/android/view/accessibility/flags/accessibility_flags.aconfig:227`,
off by default). `ColorDisplayService` registers observers on
`Settings.Secure.ACCESSIBILITY_COLOR_FILTER` and
`ACCESSIBILITY_COLOR_FILTER_ENABLED`. It drives `ColorFilterTintController`
(`frameworks/base/services/core/java/com/android/server/display/color/ColorFilterTintController.java:35-166`)
at priority `LEVEL_COLOR_MATRIX_COLOR_FILTER` (`225`).

`ColorFilterTintController.setMatrix()` checks that the configured tint is a
pure HSV hue with saturation and brightness at or above `0.95`. Otherwise it
falls back to `R.integer.config_colorFilterDefaultIntensity` (`40`) and
`R.integer.config_colorFilterDefaultColor` (`0x0000FF`). It clamps the
intensity factor between `0.2f` (`MIN_TINT_COEFFICIENT`) and `1.0f`
(`MAX_TINT_COEFFICIENT`) and scales the RGB matrix diagonal channels.

Enabling the color filter triggers two display restrictions and a brightness
compensation step:

1. **Color mode and HDR limits**: `ColorDisplayService.isAccessibilityEnabled()`
   (`ColorDisplayService.java:820-823`) now includes
   `isAccessibilityColorFilterEnabled()`. When active, `getColorModeInternal()`
   (`ColorDisplayService.java:1287-1294`) selects
   `R.integer.config_accessibilityColorMode` when non-negative, avoiding
   wide-gamut and HDR rendering that clips under heavy channel attenuation.

2. **Display White Balance suppression**: `updateDisplayWhiteBalanceStatus()`
   (`ColorDisplayService.java:1095-1099`) disables Display White Balance while
   any accessibility color transform is active.

3. **Luminance compensation**: `ColorFilterTintController.getLuminance()`
   (`ColorFilterTintController.java:142-150`) computes BT.709 relative
   luminance from the sRGB matrix coefficients.
   `BrightnessMappingStrategy.SimpleMappingStrategy.getBrightness()`
   (`BrightnessMappingStrategy.java:969-977`) calls
   `ColorDisplayServiceInternal.getColorFilterAdjustedBrightnessNits()` after
   Display White Balance adaptation to boost requested nits.

---

## 24.11 Display Power

### 24.11.1 DisplayPowerController: The State Machine

`DisplayPowerController` manages the power
state of a single display. It runs on its own handler and communicates
asynchronously with both `PowerManagerService` (via `DisplayPowerCallbacks`)
and the display hardware.

```java
// frameworks/base/services/core/java/com/android/server/display/
//     DisplayPowerController.java
final class DisplayPowerController implements
        AutomaticBrightnessController.Callbacks,
        DisplayWhiteBalanceController.Callbacks {
    // Message types
    private static final int MSG_UPDATE_POWER_STATE = 1;
    private static final int MSG_SCREEN_ON_UNBLOCKED = 2;
    private static final int MSG_SCREEN_OFF_UNBLOCKED = 3;
    // ...
}
```

### 24.11.2 Display Power States

The display follows a strict state machine:

```mermaid
stateDiagram-v2
    [*] --> OFF
    OFF --> ON : POLICY_BRIGHT or POLICY_DIM
    ON --> DOZE : POLICY_DOZE
    ON --> OFF : POLICY_OFF
    DOZE --> DOZE_SUSPEND : timeout
    DOZE --> ON : user interaction
    DOZE_SUSPEND --> DOZE : proximity wakeup
    DOZE_SUSPEND --> OFF : POLICY_OFF
    DOZE --> OFF : POLICY_OFF
    ON --> ON_SUSPEND : suspend request

    state ON {
        BRIGHT --> DIM : timeout
        DIM --> BRIGHT : user interaction
    }
```

The `DisplayPowerRequest` from `PowerManagerService` specifies the
desired policy:

| Policy | Description |
|--------|-------------|
| `POLICY_OFF` | Display completely off |
| `POLICY_DOZE` | Low-power always-on display (AOD) |
| `POLICY_DIM` | Display dimmed (approaching sleep) |
| `POLICY_BRIGHT` | Normal brightness |

### 24.11.3 Brightness Control

The brightness pipeline in `DisplayPowerController` involves multiple
strategies:

```mermaid
graph TD
    subgraph "Brightness Inputs"
        USER["User Setting<br/>(brightness slider)"]
        AUTO["AutomaticBrightnessController<br/>(light sensor)"]
        CLAMP["BrightnessClamperController<br/>(thermal, power, HBM)"]
    end

    subgraph "DisplayBrightnessController"
        DBC["Strategy Selection"]
        STRAT["DisplayBrightnessStrategy"]
    end

    subgraph "Output"
        ANIM["RampAnimator<br/>(smooth transitions)"]
        DPS["DisplayPowerState<br/>(screen brightness)"]
        SF6["SurfaceFlinger<br/>(setDisplayBrightness)"]
    end

    USER --> DBC
    AUTO --> DBC
    CLAMP --> DBC
    DBC --> STRAT
    STRAT --> ANIM
    ANIM --> DPS
    DPS --> SF6
```

**AutomaticBrightnessController** reads from the ambient light sensor and
applies the user's brightness curve configuration (`BrightnessConfiguration`)
to determine the target brightness. It supports multiple modes:

| Mode | Constant | Description |
|------|----------|-------------|
| Default | `AUTO_BRIGHTNESS_MODE_DEFAULT` | Standard auto-brightness |
| Idle | `AUTO_BRIGHTNESS_MODE_IDLE` | Lower brightness when idle |
| Doze | `AUTO_BRIGHTNESS_MODE_DOZE` | AOD brightness curve |
| Bedtime Wear | `AUTO_BRIGHTNESS_MODE_BEDTIME_WEAR` | Wear OS bedtime mode |

**BrightnessClamperController**
(`frameworks/base/services/core/java/com/android/server/display/brightness/clamper/BrightnessClamperController.java`)
enforces brightness limits through a set of `BrightnessModifier` implementations
in the same package, each contributing a cap or floor:

- Thermal throttling (`BrightnessThermalModifier`) reduces brightness when the
  device is hot
- Power constraints (`BrightnessPowerModifier`) and low-power mode
  (`BrightnessLowPowerModeModifier`)
- HDR brightness boost (`HdrBrightnessModifier`)
- Low/high ambient-lux limits (`BrightnessLowLuxModifier`,
  `BrightnessMaxLuxModifier`) and Wear bedtime mode
  (`BrightnessWearBedtimeModeModifier`)

Android 17 adds a dedicated `MODIFIER_SUNLIGHT` brightness reason
(`BrightnessReason.MODIFIER_SUNLIGHT = 0x40` in
`frameworks/base/services/core/java/com/android/server/display/brightness/BrightnessReason.java`)
so that brightness applied to fight direct sunlight is tracked distinctly from
ordinary auto-brightness. The r2 release completes folding the former
`NormalBrightnessModeController` into `BrightnessClamperController` and removes
the `refactor_normal_brightness_mode_controller` flag.

**BrightnessRangeOverrideModifier** enforces caller-requested min and max
brightness bounds without changing the underlying slider range. Behind
`com.android.server.display.feature.flags.min_brightness_override_enabled`
(`frameworks/base/services/core/java/com/android/server/display/feature/display_flags.aconfig:340`,
enabled read-only in `cp4a`), `DisplayManager.setBrightnessRangeOverride()`
(`DisplayManager.java:1724`) bounds display brightness. The `@Hide` method
requires `CONTROL_DISPLAY_BRIGHTNESS` (`DisplayManagerService.java:6778-6784`).
Callers pass a `BrightnessRangeOverrideRequest`
(`frameworks/base/core/java/android/hardware/display/BrightnessRangeOverrideRequest.java:40`).
It carries a reason (`REASON_NONE`, `REASON_USER_AUTHENTICATION`, or
`REASON_SHELL_REQUEST`), min and max bounds, a `BrightnessUnit`, and an
optional animation duration. `DisplayManagerService.toBrightnessRangeOverride()`
(`DisplayManagerService.java:5180-5202`) converts bounds to raw units and
forwards a `BrightnessRangeOverride` to `DisplayPowerController`.

`BrightnessRangeOverrideModifier`
(`frameworks/base/services/core/java/com/android/server/display/brightness/clamper/BrightnessRangeOverrideModifier.java:55`)
stores active overrides keyed by reason and intersects their ranges. If ranges
do not overlap, the lowest maximum bound wins. Each entry links to the caller's
`IBinder` death recipient for cleanup, and clamping sets
`BrightnessReason.MODIFIER_RANGE_OVERRIDE` (`0x100`). The shell command
`cmd display override-brightness-range` exposes this API for testing
(`DisplayManagerShellCommand.java:140-143`).

**Per-thermal-level brightness floors** extend `BrightnessPowerModifier`
(`BrightnessPowerModifier.java:310-372`) alongside power-quota caps.
`DisplayDeviceConfig.loadPowerThrottlingMaps()`
(`DisplayDeviceConfig.java:1884-1906`) parses an optional `brightnessFloor` per
`PowerThrottlingPoint` into `DisplayDeviceConfig.PowerThrottlingData.ThrottlingLevel`
(`DisplayDeviceConfig.java:2354-2370`). During `recalculateBrightnessCap()`,
`getBrightnessFloorForThermalStatus()` selects the floor for the active thermal
status and falls back to `PowerThrottlingConfigData.brightnessLowestCapAllowed`
when unset.

**Multi-Point auto-brightness configs** add `multipoint_auto_brightness`
(`display_flags.aconfig:374`, off in `cp4a` and enabled in `trunk_staging`)
with `R.integer.config_autoBrightnessShortTermModelQueueMaxPoints`
(`frameworks/base/core/res/res/values/config.xml:1874`, default `1`). This
prepares the short-term model configuration for multi-point user adjustments,
though `AutomaticBrightnessController` does not yet consume it in r2.

**Plugin brightness and HDR overrides** expose two plugin hooks in `cp4a`
(`enable_hdr_override_plugin_type` at `display_flags.aconfig:114` and
`enable_max_brightness_cap_override_plugin_type` at `:122`, both enabled
read-only). `PluginManager.Injector.getEnabledPluginTypes()`
(`frameworks/base/services/core/java/com/android/server/display/plugin/PluginManager.java:126-135`)
registers `PluginType.HDR_BOOST_OVERRIDE` and
`PluginType.MAX_BRIGHTNESS_CAP_OVERRIDE`. `HdrBrightnessModifier`
(`HdrBrightnessModifier.java:631-639`) subscribes to HDR boost overrides, while
`BrightnessPluginModifier` (`BrightnessPluginModifier.java:180-189`) and
`HighBrightnessModeController.Injector.isMaxBrightnessCapOverridePluginTypeEnabled()`
(`HighBrightnessModeController.java:565-567`) apply max-brightness cap
overrides.

**Window brightness units** add `WindowManager.LayoutParams.screenBrightnessUnit`
(`frameworks/base/core/java/android/view/WindowManager.java:4271-4274`), gated
by `layout_params_brightness_unit` (`display_flags.aconfig:5`, enabled read-only
in `cp4a`). It defaults to `DisplayManager.BRIGHTNESS_UNIT_RAW`
(`DisplayManager.java:835-836`). `RootWindowContainer`
(`frameworks/base/services/core/java/com/android/server/wm/RootWindowContainer.java:976-984`)
forwards the unit inside `DisplayBrightnessOverrideRequest`.
`DisplayManagerService.getBrightnessByUnit()` (`DisplayManagerService.java:6854-6855`)
returns raw brightness directly when `BRIGHTNESS_UNIT_RAW` is requested.

### 24.11.4 Always-On Display (AOD)

AOD support requires coordination between `DisplayPowerController`,
`DreamManagerService`, and SurfaceFlinger:

1. **DreamManagerService** starts the AOD dream (a `DreamService` with
   `ACTIVITY_TYPE_DREAM`).
2. **DisplayPowerController** transitions to `POLICY_DOZE`, setting the
   display to a low-power state.
3. **SurfaceFlinger** may switch to a special display mode with reduced
   refresh rate and limited color depth.
4. **DisplayPowerState** manages the screen brightness to the AOD level.

The `ColorFade` animation (the screen-off effect) is rendered using
OpenGL ES, creating a smooth fade-to-black or fade-to-AOD transition.

### 24.11.5 Sleep Tokens

Sleep tokens are the mechanism by which display power state interacts with
the Activity lifecycle. `ActivityTaskManagerService` acquires sleep tokens
when displays go to sleep, which freezes the activity lifecycle -- no
activity resumes or pauses while the display is off.

When `DisplayPowerController` signals screen-off, it triggers:

1. `PowerManager.goToSleep()` -- Initiates the sleep sequence
2. `PhoneWindowManager` calls `DisplayPolicy.screenTurnedOff()`, which
   acquires the token via
   `DisplayContent.addSleepToken(DISPLAY_OFF_SLEEP_TOKEN_TAG)` -- freezing
   the activity lifecycle for the display
3. Activities in the RESUMED state are paused
4. The window manager applies the `DISPLAY_STATE_OFF` flag

When the display wakes, the sleep token is released, and the foreground
activity is resumed.

### 24.11.6 Proximity Sensor

`DisplayPowerProximityStateController` manages the proximity sensor that
turns off the display during phone calls:

```mermaid
stateDiagram-v2
    [*] --> Unknown
    Unknown --> Near : sensor reports NEAR
    Unknown --> Far : sensor reports FAR
    Near --> Far : sensor reports FAR
    Far --> Near : sensor reports NEAR
    Near --> Unknown : timeout / call ended
```

When proximity is NEAR and a phone call is active, the display is forced
off. A debounce mechanism prevents flickering when the sensor reading
oscillates.

### 24.11.7 The updatePowerState() Pipeline

The core of `DisplayPowerController` is the `updatePowerState()` method,
triggered by `MSG_UPDATE_POWER_STATE`. This is a large, single-pass method
that evaluates the current state and computes the desired display power
configuration:

```mermaid
flowchart TD
    A["MSG_UPDATE_POWER_STATE"] --> B["Read pending power request"]
    B --> C["Compute desired screen state<br/>(ON, DOZE, OFF)"]
    C --> D["Initialize display power state<br/>if first time"]
    D --> E["Handle proximity sensor"]
    E --> F["Determine brightness source<br/>(user, auto, override)"]
    F --> G["Apply brightness clamping<br/>(thermal, HBM, RBC)"]
    G --> H["Compute brightness ramp<br/>(fast for user, slow for auto)"]
    H --> I["Apply color fade animation<br/>(screen on/off effect)"]
    I --> J["Set display brightness<br/>via DisplayBlanker"]
    J --> K["Report screen state<br/>to policy (TURNING_ON, ON, etc.)"]
    K --> L{"State settled?"}
    L -->|"No"| M["Re-post MSG_UPDATE_POWER_STATE"]
    L -->|"Yes"| N["Report ready to PowerManager"]
```

The method uses a state machine for tracking screen-on/off reporting:

| State | Constant | Meaning |
|-------|----------|---------|
| Unreported | `REPORTED_TO_POLICY_UNREPORTED` (-1) | Initial state |
| Screen off | `REPORTED_TO_POLICY_SCREEN_OFF` (0) | Display confirmed off |
| Turning on | `REPORTED_TO_POLICY_SCREEN_TURNING_ON` (1) | Display powering up |
| Screen on | `REPORTED_TO_POLICY_SCREEN_ON` (2) | Display confirmed on |
| Turning off | `REPORTED_TO_POLICY_SCREEN_TURNING_OFF` (3) | Display powering down |

### 24.11.8 Brightness Ramp Animations

`DisplayPowerController` uses `DualRampAnimator` (a nested helper class in
`RampAnimator` that drives two `RampAnimator` instances) to smoothly
transition brightness. The dual ramp animates the screen brightness and the
SDR brightness simultaneously:

- **Increase ramp**: Maximum time `mBrightnessRampIncreaseMaxTimeMillis`
  (e.g., 2000ms for a gentle brightening when going outdoors)
- **Decrease ramp**: Maximum time `mBrightnessRampDecreaseMaxTimeMillis`
  (e.g., 5000ms for a gentle dimming when going indoors)
- **Idle ramps**: Separate, typically longer ramp times for when the
  device is idle

The ramp skipping logic (`RAMP_STATE_SKIP_INITIAL`,
`RAMP_STATE_SKIP_AUTOBRIGHT`) allows the initial brightness set on
screen-on to be applied instantly without animation. This avoids a visible
brightness ramp when the screen turns on.

Under `smart_adaptive_brightness` (`display_flags.aconfig:228`, enabled
read-only in `cp3a`), ramp limits also scale with ambient light jumps.
`DisplayDeviceConfig.loadAutoBrightnessLuxDeltaToRampLimits()`
(`DisplayDeviceConfig.java:1947-1981`) builds `mLuxDeltaToRampIncreaseMaxMillis`
and `mLuxDeltaToRampDecreaseMaxMillis` linear splines from
`LuxDeltaRampLimitPoint` entries. `DisplayPowerController.setAnimatorConfig()`
(`DisplayPowerController.java:1221-1232`) passes those splines to
`RampAnimator.setAnimationTarget()` (`RampAnimator.java:128-138`), which
interpolates per-transition caps from the lux delta.

### 24.11.9 High Brightness Mode (HBM)

`HighBrightnessModeController` manages the display's peak brightness
capability, which is typically limited by thermal constraints:

```mermaid
stateDiagram-v2
    [*] --> Normal
    Normal --> HBM_SV : Sunlight detected, lux > threshold
    HBM_SV --> Normal : Sunlight absent or thermal limit
    Normal --> HBM_HDR : HDR content displayed
    HBM_HDR --> Normal : No HDR content
    HBM_SV --> Throttled : Thermal warning
    Throttled --> Normal : Temperature drops
```

`HighBrightnessModeMetadataMapper` maintains the HBM metadata
(`HighBrightnessModeMetadata`) for each display. It tracks the running time in
HBM to enforce time-in-state limits that protect the display hardware.

### 24.11.10 Brightness Nit Ranges

The display pipeline records a detailed nit-based brightness range for
telemetry. It has 37 buckets from 0-1 nits through 2750-3000 nits. In Android 17
this lives in the extracted `DisplayBrightnessReporter`, not directly in
`DisplayPowerController`:

```java
// frameworks/base/services/core/java/com/android/server/display/brightness/
//     DisplayBrightnessReporter.java
private static final float[] BRIGHTNESS_RANGE_BOUNDARIES = {
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 20, 30, 40, 50, 60, 70, 80,
    90, 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 1200,
    1400, 1600, 1800, 2000, 2250, 2500, 2750, 3000
};
```

Similarly, ambient light levels are bucketed into 14 lux ranges from
0-0.1 through 30000-100000 lux for brightness event tracking. These
statistics feed into `BrightnessTracker` for adaptive brightness model
improvement and `FrameworkStatsLog` for platform telemetry.

### 24.11.11 Lead-Follower Brightness

Some devices have multiple displays that should share brightness. An example is
a foldable where the inner and outer displays should have consistent brightness.
For these devices, `DisplayPowerController` supports a lead-follower model:

```java
private int mLeadDisplayId = Layout.NO_LEAD_DISPLAY;
```

When `mLeadDisplayId` is set, the follower display mirrors the leader's
brightness decisions. It does not run its own auto-brightness
algorithm. The leader-follower relationship is defined in the `Layout`
configuration from `DeviceStateToLayoutMap`.

### 24.11.12 Display Offload

`DisplayOffloadSession` supports offload of display updates to a
co-processor (e.g., for watch faces on Wear OS). When offload is active,
the main processor can enter deep sleep while the co-processor handles
simple display updates (time, complications). The session is managed
through `DisplayOffloadSessionImpl` in `DisplayManagerService`.

The screen needs to turn on while offload is active (e.g., wrist
raise). Then the `MSG_OFFLOADING_SCREEN_ON_UNBLOCKED` message coordinates
the handoff from the co-processor back to the main display pipeline.
This handoff is tracked via the `SCREEN_ON_BLOCKED_BY_DISPLAYOFFLOAD_TRACE_NAME`
trace marker.

---

## 24.12 Connected Displays and the Display Topology API

Android's external-display story matured substantially in Android 17. Earlier
releases mostly mirrored the built-in panel to an HDMI or USB-C sink. Android 17
introduces a first-class *display topology*. The system persists this topology
and exposes it to apps. Android 17 also adds content-mode management. With it, a
connected display can extend the workspace and not only mirror it.

### 24.12.1 The Topology Data Model

A topology describes the spatial arrangement of every active display as a tree.
`DisplayTopology`
(`frameworks/base/core/java/android/hardware/display/DisplayTopology.java`)
stores each display as a `TreeNode` attached to its parent on one of four sides:

```java
// frameworks/base/core/java/android/hardware/display/DisplayTopology.java
public static final int POSITION_LEFT = 0;
public static final int POSITION_TOP = 1;
public static final int POSITION_RIGHT = 2;
public static final int POSITION_BOTTOM = 3;
```

Each node carries a logical size, a density, and the attachment side relative to
its parent. It also carries a floating-point offset (in density-independent
pixels) along the shared edge. `DisplayTopology` provides `addDisplay()`, `removeDisplay()`,
`rearrange()`, and a `normalize()` step that clamps offsets and removes
overlaps so adjacent displays stay edge-connected. The input system
consumes a flattened `DisplayTopologyGraph`
(`frameworks/base/core/java/android/hardware/display/DisplayTopologyGraph.java`)
adjacency view to move the pointer across the seam between displays.

### 24.12.2 The Public DisplayManager API

Apps and system UI read and adjust the arrangement through new
`DisplayManager` methods, all guarded by the `display_topology_api` flag:

```java
// frameworks/base/core/java/android/hardware/display/DisplayManager.java
@FlaggedApi(Flags.FLAG_DISPLAY_TOPOLOGY_API)
public DisplayTopology getDisplayTopology();
public void setDisplayTopology(DisplayTopology topology);
public void registerTopologyListener(Executor executor,
        Consumer<DisplayTopology> listener);
public void unregisterTopologyListener(Consumer<DisplayTopology> listener);
```

The `display_topology_api` flag is declared `is_fixed_read_only` in
`frameworks/base/services/core/java/com/android/server/display/feature/display_flags.aconfig`,
so on a given build the API is either compiled in or compiled out.

### 24.12.3 Coordinator and Per-User Persistence

```mermaid
graph TD
    APP["App / System UI"] -->|"get/set/listen"| DM["DisplayManager"]
    DM --> DMS12["DisplayManagerService"]
    DMS12 --> COORD["DisplayTopologyCoordinator"]
    COORD -->|"onDisplayAdded/Changed/Removed"| TOPO["DisplayTopology<br/>(in-memory tree)"]
    COORD -->|"save/restore"| STORE["DisplayTopologyStore<br/>(interface)"]
    STORE --> XML["DisplayTopologyXmlStore<br/>(per-user XML)"]
    XML --> FILE["data/system_ce/&lt;userId&gt;/<br/>display_topology.xml"]
    COORD -->|"DisplayTopologyGraph"| INPUT["Input (cross-display pointer)"]
```

`DisplayTopologyCoordinator`
(`frameworks/base/services/core/java/com/android/server/display/DisplayTopologyCoordinator.java`)
maintains the live topology and reacts to display add, change, and remove
events. It delegates persistence to `DisplayTopologyStoreManager`
(`frameworks/base/services/core/java/com/android/server/display/DisplayTopologyStoreManager.java:37-55`),
which orchestrates a four-tier `DisplayTopologyStore` hierarchy backed by
`DisplayTopologyXmlStore`:

- **Vendor and product stores**: Immutable stores reading pre-defined files
  under `etc/displayconfig/` in `Environment.getVendorDirectory()` and
  `Environment.getProductDirectory()` (`:54-64`). `saveTopology()` refuses to
  overwrite topologies defined in these stores (`:110-113`).
- **System store**: A mutable store under `Environment.getDataSystemDirectory()`
  (`:66-69,96-101`), gated by `last_used_topologies_store`
  (`display_flags.aconfig:48`, enabled read-only in `cp4a`). It caches the most
  recently used topologies for the login screen, new users, and headless system
  users. For `USER_SYSTEM` in headless mode, `shouldUseUserStore()` (`:225-228`)
  skips the user store.
- **User store**: A mutable per-user store under
  `Environment.getDataSystemCeDirectory(userId)` (`:50-52`). It batches writes
  using `MIN_REORDER_WHICH_TRIGGERS_PERSISTENCE = 10` so minor reorderings do
  not thrash flash storage.

`restoreTopology()` (`DisplayTopologyStoreManager.java:131-155`) checks the
user, system, vendor, and product stores in order. When a user misses and falls
back to the system store, it copies that topology into the user store
(`:140-147`; `DisplayTopologyCoordinator.java:252-269`).

`InputManager` receives `DisplayTopologyGraph` updates through
`InputReader::onDisplayTopologyChanged()`
(`frameworks/native/services/inputflinger/reader/InputReader.cpp:1041`) to keep
cross-display pointer routing synchronized.

### 24.12.4 Content Mode: Mirror versus Extend

The other half of the connected-display work is *content-mode management*,
gated by the `enable_display_content_mode_management` flag (namespace
`lse_desktop_experience`). When enabled, a connected display may run in either
mirror or extended mode, and the default for a capable external display becomes
extended.

A display advertises its ability to switch via
`DisplayDeviceInfo.FLAG_ALLOWS_CONTENT_MODE_SWITCH`
(`1 << 20`). `LogicalDisplay.canHostTasksLocked()` uses that flag to decide
whether the display can host its own task stack. Otherwise the display only
reflects the default display. The user preference is stored in
`Settings.Secure.MIRROR_BUILT_IN_DISPLAY` (1 = mirror, 0 = extend).
`DisplayGroupAllocator` chooses each display's content mode and group.

Two policy classes split the work.

`SecondaryDisplayPolicy`
(`frameworks/base/services/core/java/com/android/server/display/SecondaryDisplayPolicy.java`)
governs how a newly connected display is treated. For example, it downgrades a
desktop-mode preference to "ask" when desktop mode is unavailable.

`ExternalDisplayPolicy`
(`frameworks/base/services/core/java/com/android/server/display/ExternalDisplayPolicy.java`)
gates external displays on thermal headroom. It registers a
`SkinThermalStatusObserver`. When the skin temperature reaches a critical level,
it calls `disableExternalDisplays()`. Then it emits `EVENT_DISPLAY_CONNECTED` to
notify the rest of the system. Usage telemetry (mirroring, extended,
presentation) flows through `ExternalDisplayStatsService`.

Connected-display content mode also covers capable virtual displays behind
`virtual_displays_connected_displays_in_dms` (`display_flags.aconfig:189`,
enabled read-only in `cp4a`). When `Flags.virtualDisplaysSupportDesktopMode()`
and `Flags.virtualDisplaysConnectedDisplaysInDms()` are both true,
`DisplayManagerService.createVirtualDisplayInternal()`
(`DisplayManagerService.java:2295-2297`) omits `VIRTUAL_DISPLAY_FLAG_DEVICE_DISPLAY_GROUP`
for displays with `VIRTUAL_DISPLAY_FLAG_ALLOWS_CONTENT_MODE_SWITCH` so
`DisplayGroupAllocator` assigns them. `updateMirrorBuiltInDisplaySettingLocked()`
(`DisplayManagerService.java:1479-1482`) also triggers
`mLogicalDisplayMapper.updateLogicalDisplaysLocked()` when capability changes.

### 24.12.5 Wireless Connected Displays Stack (Scaffolded)

`frameworks/libs/systemui/displaylib` and SystemUI add a wireless connected
displays stack gated by `com.android.systemui.wireless_connected_displays`
(`frameworks/base/packages/SystemUI/aconfig/systemui.aconfig:2492`, off by
default in r2).

#### Wireless Connected Displays Architecture

```mermaid
flowchart LR
    TILE["WirelessConnectedDisplaysTileModule<br/>(QS tile + dialog)"] --> VM["WirelessDisplaysViewModel"]
    VM --> INT["WirelessDisplaysInteractor<br/>(displaylib)"]
    TILE_INT["WirelessDisplaysTileDataInteractor"] --> INT
    INT --> REPO["WirelessDisplaysRepository<br/>(StateFlow + connect/disconnect)"]
    REPO -.->|"r2 placeholder binding"| NOOP["NoOpWirelessDisplaysRepository"]
```

In `displaylib`, `WirelessDisplaysRepository`
(`frameworks/libs/systemui/displaylib/src/com/android/app/displaylib/wireless/data/WirelessDisplaysRepository.kt:24`)
exposes `availableWirelessDisplays` as a `StateFlow<List<WirelessDisplay>>`. It
also tracks visible UIs (`WirelessDisplaysUiType.MINIMAL` or `FULL`) and
provides suspend `connect()` and `disconnect()` operations returning
`WirelessDisplayConnectionResult`. `WirelessDisplaysInteractor`
(`WirelessDisplaysInteractor.kt:27`) wraps the repository with connection-state
helpers.

In SystemUI, `WirelessConnectedDisplaysTileModule`
(`frameworks/base/packages/SystemUI/src/com/android/systemui/qs/tiles/impl/display/wireless/WirelessConnectedDisplaysTileModule.kt:40`)
registers the `wireless_connected_displays` Quick Settings tile.
`WirelessDisplaysTileDataInteractor` and
`WirelessDisplaysTileUserActionInteractor` wire the tile to
`WirelessDisplaysViewModel`, `WirelessDisplaysTileDetailsViewModel`, and
`WirelessConnectedDisplaysTileDialogContent`.

In Android 17 r2 this stack remains scaffolded: `ReferenceSystemUIModule`
(`ReferenceSystemUIModule.java:205`) includes `WirelessConnectedDisplaysModule`,
which binds `NoOpWirelessDisplaysRepository`
(`WirelessConnectedDisplaysModule.kt:32`) as a placeholder.
`NoOpWirelessDisplaysRepository` emits an empty list and ignores connection
calls, and `WirelessDisplaysTileDetailsViewModel.clickOnSettingsButton()`
(`WirelessDisplaysTileDetailsViewModel.kt:38-40`) is still a `TODO` stub.

## 24.13 Adaptive Refresh Rate, HDR, and Display LUTs

Android 17 advances three rendering-quality areas. All three end in
SurfaceFlinger and the Hardware Composer. They are adaptive refresh rate, HDR on
connected displays, and per-layer color lookup tables.

### 24.13.1 Adaptive Refresh Rate and Frame-Rate Categories

A variable-refresh-rate (VRR) panel can run a continuum of refresh rates rather
than a small set of fixed modes. SurfaceFlinger detects this through
`DisplayMode.getVrrConfig()` and caches it as `mIsVrrDisplay` in
`RefreshRateSelector`
(`frameworks/native/services/surfaceflinger/Scheduler/RefreshRateSelector.h`).
Because exact-Hz requests are a poor fit for a continuum, apps increasingly
express intent as a *frame-rate category* instead:

```java
// frameworks/base/core/java/android/view/Surface.java
public static final int FRAME_RATE_CATEGORY_DEFAULT = 0;
public static final int FRAME_RATE_CATEGORY_NO_PREFERENCE = 1;
public static final int FRAME_RATE_CATEGORY_LOW = 2;
public static final int FRAME_RATE_CATEGORY_NORMAL = 3;
public static final int FRAME_RATE_CATEGORY_HIGH_HINT = 4;
public static final int FRAME_RATE_CATEGORY_HIGH = 5;
```

`RefreshRateSelector` maps these categories onto Hz ranges anchored at
`kFrameRateCategoryRateNormal = 60_Hz` and `kFrameRateCategoryRateHigh = 90_Hz`
(with `kMinSupportedFrameRate = 20_Hz`). A category vote arrives as
`LayerVoteType::ExplicitCategory` (Section 24.3.6).

```mermaid
graph TD
    VRI13["ViewRootImpl<br/>setPreferredFrameRateCategory()"] -->|"Transaction.setFrameRateCategory()"| LFE["Layer (SurfaceFlinger)"]
    LFE --> LI["LayerInfo<br/>(isVoteValidForMrr)"]
    LI -->|"ExplicitCategory vote"| RRS13["RefreshRateSelector<br/>(VRR vs MRR)"]
    RRS13 --> RANGE["Hz range<br/>(Normal 60-120, High 90-120)"]
```

The Android 17 churn around this is mostly refinement of an API that first
landed in 16. `Display.hasArrSupport()`
(`frameworks/base/core/java/android/view/Display.java:1363`) lets callers skip
`setFrameRateCategory` on multiple-refresh-rate (MRR) panels. `LayerInfo::isVoteValidForMrr()`
restricts category votes to ARR/VRR devices unless the `frame_rate_category_mrr`
flag is set. Android 17 also adds `Display.getFrameRateVelocityMapping()`. It
returns `FrameRateVelocityPoint` entries, so scrolling content can map fling
velocity to a target rate.

In Android 17 r2, DisplayManager framework classes rename VRR terminology to ARR
(`DisplayDeviceConfig.mArrSupportEnabled`,
`DisplayModeDirector.isArrSupportedLocked()`, `hasLowLightArrConfig()`, and
`DisplayModeFactory.createArrSyntheticModes()` with
`Display.Mode.FLAG_ARR_RENDER_RATE`). SurfaceFlinger's native scheduler and HAL
types retain `DisplayMode::getVrrConfig()` (`DisplayMode.h:163`) and
`RefreshRateSelector::mIsVrrDisplay` (`RefreshRateSelector.h:559`).
`DisplayModeDirector` also clears `PRIORITY_USER_SETTING_PEAK_REFRESH_RATE` caps
on ARR-capable displays (`DisplayModeDirector.java:1261-1274`), and
`FrameRateVelocityPoint` (`FrameRateVelocityPoint.java:32-58`) switches its
velocity field to `dpPerSecond`. The MRR-specific flags `frame_rate_category_mrr`
and `mrr_full_frame_rate_list` live in
`frameworks/native/services/surfaceflinger/surfaceflinger_flags_new.aconfig`.

### 24.13.2 HDR on Connected Displays

HDR output is no longer limited to the built-in panel. Android 17 adds the
`connected_display_hdr_v3` flag (namespace `core_graphics`, in
`surfaceflinger_flags_new.aconfig`) on top of the earlier
`connected_display_hdr_v2`. These flags enable HDR selection on external displays.
System-wide HDR conversion is still expressed through `HdrConversionMode`:

```java
// frameworks/base/core/java/android/hardware/display/HdrConversionMode.java
public static final int HDR_CONVERSION_UNSUPPORTED = 0;
public static final int HDR_CONVERSION_PASSTHROUGH = 1;
public static final int HDR_CONVERSION_SYSTEM = 2;
public static final int HDR_CONVERSION_FORCE = 3;
```

For refresh-rate policy, HDR preference now participates in the framework vote
system through `HdrPreferenceVote`
(`frameworks/base/services/core/java/com/android/server/display/mode/HdrPreferenceVote.java`).
Its `updateSummary()` ANDs an `allowHdr` flag. A system or battery-driven
vote can then veto HDR even when the user requested it. DMS still honors
per-device disabled HDR types through `mUserDisabledHdrTypes`. SurfaceFlinger
handles HDR screenshot tonemapping in `ScreenCaptureOutput.cpp:96-113` via
`mEnableLocalTonemapping` and FP16 `targetHdrSdrRatio` (the earlier
`true_hdr_screenshots` and `local_tonemap_screenshots` flags were removed in
r2).

### 24.13.3 Display Colour LUTs

Android 17 exposes a public API to attach color lookup tables (LUTs) to a
surface. The API gives apps and the system fine-grained control over the display
color transform, beyond the global matrix pipeline of Section 24.10. The native
representation is `DisplayLuts`
(`frameworks/native/libs/gui/include/gui/DisplayLuts.h`). It carries one or
more `Entry` records (each with a dimension, size, and sampling key) plus a
shared-memory file descriptor that holds the LUT data. `LutProperties`
(`frameworks/native/libs/gui/aidl/android/gui/LutProperties.aidl`) describes the
HAL capability.

The framework surface is
`frameworks/base/core/java/android/hardware/DisplayLuts.java` and
`frameworks/base/core/java/android/hardware/LutProperties.java`:

```java
// frameworks/base/core/java/android/hardware/LutProperties.java
public static final int ONE_DIMENSION = 1;
public static final int THREE_DIMENSION = 3;
public static final int SAMPLING_KEY_RGB = 0;
public static final int SAMPLING_KEY_MAX_RGB = 1;
public static final int SAMPLING_KEY_CIE_Y = 2;
```

A LUT is attached per layer via `SurfaceControl.Transaction.setLuts()` (a
`null` argument clears it). An app can discover device support through
`OverlayProperties.getLutProperties()`. Only internal and external displays
report real device capabilities -- for other display types, including virtual
displays, `Display.getOverlaySupport()` returns the default
`OverlayProperties`. The entire surface is guarded by the `luts_api` flag.

### 24.13.4 Picture Profiles

A related, system-level facility lets a connected TV-style display apply
hardware picture processing (gamma, color temperature, hue, saturation) per
layer. A `PictureProfile`
(`frameworks/base/media/java/android/media/quality/PictureProfile.java`) is
identified at the surface layer by an opaque `PictureProfileHandle` and applied
through `SurfaceControl.Transaction.setPictureProfileHandle()`. The
hardware can process only a limited number of layers at once. For this reason,
the active set is bounded by `SurfaceControl.getMaxPictureProfiles()` and arbitrated by content
priority. Profiles carry per-HDR-stream-status variants (SDR, HDR10, Dolby
Vision, HLG, HDR10+, HDR Vivid) and are managed through `MediaQualityManager`.
The feature is gated by the `apply_picture_profiles` flag.

## 24.14 RenderEngine and Multi-Display Modeset in Android 17

Two lower-level reworks underpin the features above.

### 24.14.1 Skia Graphite RenderEngine Rollout

SurfaceFlinger's GPU client-composition path (RenderEngine, Section 24.7.10)
is migrating from Skia Ganesh to Skia Graphite on Vulkan. Android 17 r2 removes
`force_compile_graphite_renderengine` and adds the read-only
`ro.surface_flinger.renderengine_graphite_vulkan` property
(`frameworks/native/services/surfaceflinger/sysprop/SurfaceFlingerProperties.sysprop:577-582`).
`isDeviceConfiguredForGraphite()` (`SurfaceFlinger.cpp:967-996`) checks that
property alongside the opt-in rollout flags
(`graphite_renderengine_preview_rollout`,
`graphite_renderengine_preview2_rollout`, and
`graphite_renderengine_desktop_rollout`). On debuggable builds,
`debug.renderengine.graphite` overrides the choice, and RenderEngine retries
transient Vulkan initialization failures instead of falling back to GaneshGL.

### 24.14.2 Atomic Multi-Display Modeset

The connected-display and topology features rest on a reworked modeset path in
SurfaceFlinger. This path can change the modes of several displays atomically,
not one at a time.

The Android 17 work adds three parts. They are a
`SurfaceControl` atomic-modeset API, a display-command modeset implementation,
and a modeset state machine. The `modeset_multi_display`,
`display_command_modeset`, and `synced_resolution_switch` flags guard this work
in `surfaceflinger_flags_new.aconfig` (the `modeset_state_machine` flag was
removed in r2). Pacesetter selection (Section 24.3.7) was also updated to
prefer the display capable of the highest peak frame rate. The legacy HIDL power
path was removed from SurfaceFlinger. Follower (secondary) displays gain their
own refresh-rate selection and back-pressure handling so that a slow external
panel cannot stall the pacesetter.

On the framework side, `LocalDisplayAdapter` coordinates batch mode changes with
`ModeRequestManager` (`ModeRequestManager.java:49`). When
`atomic_mode_set_aggregation_enabled` (`display_flags.aconfig:270`, enabled
read-only in `cp3a`), `Flags.modesetMultiDisplay()`, and
`SurfaceControl.getMultiDisplayModeSetSupport()` are true,
`setDesiredDisplayModeSpecsLocked()` (`LocalDisplayAdapter.java:1243-1249`)
consults `ModeRequestManager.shouldPostponeModeSpecsUpdate()`
(`ModeRequestManager.java:908-927`) to hold individual specs until the batch
completes. In `updateActiveModeAndFrameOverrideChangedLocked()`
(`LocalDisplayAdapter.java:1366-1373`), if SurfaceFlinger reports an unmapped
`activeSfModeId` (`mActiveModeId == INVALID_MODE_ID`),
`enable_display_resolution_recovery` (`display_flags.aconfig:347`, enabled
read-only in `cp4a`) triggers `refreshDisplayPropertiesLocked()` (`:1642-1663`)
to re-fetch `DynamicDisplayInfo` and `DesiredDisplayModeSpecs`.

## Try It

The display stack exposes most of its internal state through `dumpsys` and
`cmd` interfaces. This is the fastest way to connect the classes in this
chapter to a running device. The following commands are all available on a
standard Android 17 build over `adb shell`:

| Command | Purpose |
|---------|---------|
| `dumpsys display` | DisplayManagerService state: logical displays, devices, groups, mode votes |
| `dumpsys SurfaceFlinger` | SurfaceFlinger layer tree and composition stats |
| `dumpsys SurfaceFlinger --frametimeline` | Per-frame timing (expected vs actual present) |
| `dumpsys SurfaceFlinger --list` | List all layers |
| `dumpsys window displays` | WindowManagerService display info |
| `dumpsys window containers` | Window container / DisplayArea hierarchy (Section 24.2) |
| `dumpsys color_display` | ColorDisplayService state (Section 24.10) |
| `dumpsys device_state` | DeviceStateManagerService posture (Section 24.5) |
| `cmd display set-brightness <0.0-1.0>` | Set display brightness |
| `cmd display override-brightness-range --min <0.0-1.0>` | Override min/max brightness bounds |
| `cmd display reset-brightness-configuration` | Reset auto-brightness |
| `wm size` / `wm density` | Display logical size and density |
| `settings put system accelerometer_rotation 0/1` | Lock/unlock rotation (Section 24.4) |

Suggested explorations:

1. **Watch a fold/unfold swap.** On a foldable (or the foldable emulator), run
   `dumpsys device_state` and `dumpsys display` before and after the
   device is folded. Confirm that the backing physical device of logical display 0
   changes. Confirm that its display ID stays the same (Section 24.5.3). Look for the
   `LOGICAL_DISPLAY_EVENT_SWAPPED` transition in the DMS dump.

2. **Force an overlay display.** Run
   `adb shell settings put global overlay_display_devices "1920x1080/320"` .
   Observe a new logical display appear in `dumpsys display` via the
   `OverlayDisplayAdapter` (Section 24.9.8). This needs no external hardware.

3. **Inspect the refresh-rate vote.** While a list scrolls, capture
   `dumpsys display`. Find the `DisplayModeDirector` vote summary
   (Section 24.1.9). Compare the resolved `DesiredDisplayModeSpecs` against the
   modes that the panel actually supports.

4. **Read the topology.** On a build with the connected-display flags enabled,
   attach an external display.
   Inspect the persisted `display_topology.xml` under the per-user system
   directory. Change the arrangement. Confirm that the file updates
   (Section 24.12.3).

5. **Trace a frame.** Capture a `perfetto` trace. Correlate the
   `FrameTimeline` events (Section 24.3.11) with the end-to-end latency
   breakdown below. A single frame from touch to photon traverses the entire
   stack:

```mermaid
sequenceDiagram
    participant HW2 as Display Panel
    participant VP2 as VSyncPredictor
    participant VDT as VSyncDispatchTimerQueue
    participant ET2 as EventThread (app)
    participant CH2 as Choreographer
    participant VRI3 as ViewRootImpl
    participant APP2 as Application View
    participant BBQ4 as BLASTBufferQueue
    participant GPU2 as GPU (RenderThread)
    participant ET3 as EventThread (sf)
    participant SF9 as SurfaceFlinger
    participant CE5 as CompositionEngine
    participant HWC5 as HWComposer
    participant DRM2 as DRM/KMS

    HW2->>VP2: HW VSYNC timestamp
    VP2->>VP2: Update linear model
    VP2->>VDT: Predicted next VSYNC
    VDT->>ET2: Timer fires (app wakeup)
    ET2->>CH2: VSYNC event via BitTube
    CH2->>CH2: CALLBACK_INPUT (process touch)
    CH2->>CH2: CALLBACK_ANIMATION
    CH2->>VRI3: CALLBACK_TRAVERSAL
    VRI3->>APP2: onMeasure/onLayout/onDraw
    APP2->>VRI3: Canvas draw commands
    VRI3->>GPU2: Flush to RenderThread
    GPU2->>BBQ4: queueBuffer (with acquire fence)
    BBQ4->>SF9: Transaction.setBuffer(...)
    VDT->>ET3: Timer fires (sf wakeup)
    ET3->>SF9: VSYNC callback
    SF9->>SF9: Apply pending transactions
    SF9->>SF9: Build LayerSnapshots
    SF9->>CE5: present(refreshArgs)
    CE5->>HWC5: validate() + presentDisplay()
    HWC5->>DRM2: Atomic commit (page flip)
    DRM2->>HW2: Scanout new frame
    HW2->>HW2: Photons reach user's eye
```

   Typical latency breakdown at 120 Hz (8.33ms period):

| Phase | Duration | Notes |
|-------|----------|-------|
| VSYNC to app wakeup | 0.5-1ms | Timer scheduling overhead |
| Input + animation | 0.5-2ms | Depends on callback complexity |
| Measure/layout/draw | 1-4ms | View tree complexity |
| GPU render | 1-3ms | Shader complexity, overdraw |
| SurfaceFlinger compose | 0.5-2ms | Depends on GPU vs HWC |
| HWC commit | 0.2-0.5ms | DRM atomic commit |
| **Total** | **3.7-12.5ms** | Must fit in 8.33ms for 120Hz |

   When the total exceeds the VSYNC period, the frame misses its deadline. It is
   presented one period late (a "jank" frame). `FrameTimeline` and
   `dumpsys SurfaceFlinger --frametimeline` expose these frames for analysis.

## Summary

The Android display system is a deep vertical stack. It begins with
hardware VSYNC interrupts and extends through native C++ composition,
Java framework services, and application-level APIs. The key architectural
decisions that define this system are:

1. **Logical/Physical separation**: `LogicalDisplay` decouples the
   system-visible display from the underlying hardware. This supports foldable
   display swapping, virtual displays, and future multi-panel configurations.

2. **DisplayArea tree**: The `DisplayAreaPolicyBuilder` creates a flexible
   container hierarchy that enforces Z-ordering. Features
   (magnification, one-handed mode, cutout hiding) can still target specific
   window-type ranges.

3. **VSYNC-driven pipeline**: Every frame starts with a predicted VSYNC
   from `VSyncPredictor`. The frame flows through `VSyncDispatchTimerQueue` to
   `EventThread`. It crosses into Java-land via `Choreographer`. It ends in
   `CompositionEngine::present()`.

4. **Transaction-based buffer delivery**: `BLASTBufferQueue` bundles buffer
   submission with geometry changes in atomic `SurfaceControl.Transaction`
   operations. This removes the class of bugs that arose from
   buffer-geometry desynchronization.

5. **Front-end/back-end split**: SurfaceFlinger's refactored architecture
   separates layer state management (`LayerLifecycleManager`,
   `LayerSnapshotBuilder`) from composition (`CompositionEngine`,
   `HWComposer`). This enables better testing, incremental updates, and
   less lock contention.

6. **Priority-ordered color transforms**: `DisplayTransformManager`
   composes multiple 4x4 color matrices (night display, white balance,
   saturation, accessibility) in a defined priority order. It produces a
   single combined transform for SurfaceFlinger.

7. **State-driven foldable support**: `DeviceStateManagerService` provides
   a clean state-machine abstraction for foldable postures.
   `LogicalDisplayMapper` handles the complex display swapping that makes
   fold/unfold transitions appear seamless to applications.

8. **Connected-display maturity (Android 17)**: a reworked atomic
   multi-display modeset path in SurfaceFlinger underlies several features.
   These are a persisted, app-visible `DisplayTopology` and content-mode
   management (mirror versus extend). They also include adaptive refresh rate
   driven by frame-rate categories, HDR on external displays, and per-layer
   color LUTs and picture profiles.

9. **Android 17 r2 refinements**: `DisplayManager.setBrightnessRangeOverride()`
   adds reason-keyed brightness bounds, and `BrightnessPowerModifier` adds
   per-thermal-level brightness floors. `ColorDisplayService` adds
   `ColorFilterTintController` with color-mode limits and luminance
   compensation. DisplayManager renames VRR symbols to ARR, while `displaylib`
   and SystemUI scaffold the wireless connected displays stack.

These subsystems interact constantly during normal device operation.
A single frame touches the VSYNC predictor, Choreographer, ViewRootImpl,
BLASTBufferQueue, the SurfaceFlinger front-end, CompositionEngine,
HWComposer, and the kernel DRM driver. This pipeline completes in
under 16 milliseconds at 60 Hz, or under 8 milliseconds at 120 Hz.

### Quick Reference: Key Source Paths

| Component | Path |
|-----------|------|
| DisplayManagerService | `frameworks/base/services/core/java/com/android/server/display/DisplayManagerService.java` |
| LogicalDisplay | `frameworks/base/services/core/java/com/android/server/display/LogicalDisplay.java` |
| LogicalDisplayMapper | `frameworks/base/services/core/java/com/android/server/display/LogicalDisplayMapper.java` |
| DisplayPowerController | `frameworks/base/services/core/java/com/android/server/display/DisplayPowerController.java` |
| ColorDisplayService | `frameworks/base/services/core/java/com/android/server/display/color/ColorDisplayService.java` |
| DisplayTransformManager | `frameworks/base/services/core/java/com/android/server/display/color/DisplayTransformManager.java` |
| VirtualDisplayAdapter | `frameworks/base/services/core/java/com/android/server/display/VirtualDisplayAdapter.java` |
| DeviceStateManagerService | `frameworks/base/services/core/java/com/android/server/devicestate/DeviceStateManagerService.java` |
| IDeviceStateService | `frameworks/hardware/interfaces/devicestate/aidl/android/frameworks/devicestate/IDeviceStateService.aidl` |
| DisplayArea | `frameworks/base/services/core/java/com/android/server/wm/DisplayArea.java` |
| DisplayAreaPolicyBuilder | `frameworks/base/services/core/java/com/android/server/wm/DisplayAreaPolicyBuilder.java` |
| DisplayAreaPolicy | `frameworks/base/services/core/java/com/android/server/wm/DisplayAreaPolicy.java` |
| DisplayRotation | `frameworks/base/services/core/java/com/android/server/wm/DisplayRotation.java` |
| SeamlessRotator | `frameworks/base/services/core/java/com/android/server/wm/SeamlessRotator.java` |
| AsyncRotationController | `frameworks/base/services/core/java/com/android/server/wm/AsyncRotationController.java` |
| DisplayCutout | `frameworks/base/core/java/android/view/DisplayCutout.java` |
| CutoutSpecification | `frameworks/base/core/java/android/view/CutoutSpecification.java` |
| Scheduler | `frameworks/native/services/surfaceflinger/Scheduler/Scheduler.h` |
| RefreshRateSelector | `frameworks/native/services/surfaceflinger/Scheduler/RefreshRateSelector.h` |
| VSyncPredictor | `frameworks/native/services/surfaceflinger/Scheduler/VSyncPredictor.h` |
| VSyncDispatchTimerQueue | `frameworks/native/services/surfaceflinger/Scheduler/VSyncDispatchTimerQueue.h` |
| EventThread | `frameworks/native/services/surfaceflinger/Scheduler/EventThread.h` |
| LayerLifecycleManager | `frameworks/native/services/surfaceflinger/FrontEnd/LayerLifecycleManager.h` |
| LayerSnapshotBuilder | `frameworks/native/services/surfaceflinger/FrontEnd/LayerSnapshotBuilder.h` |
| CompositionEngine | `frameworks/native/services/surfaceflinger/CompositionEngine/include/compositionengine/CompositionEngine.h` |
| BLASTBufferQueue | `frameworks/native/libs/gui/include/gui/BLASTBufferQueue.h` |
| DisplayTopologyCoordinator | `frameworks/base/services/core/java/com/android/server/display/DisplayTopologyCoordinator.java` |
| DisplayTopology (API) | `frameworks/base/core/java/android/hardware/display/DisplayTopology.java` |
| HdrConversionMode | `frameworks/base/core/java/android/hardware/display/HdrConversionMode.java` |
| DisplayLuts | `frameworks/native/libs/gui/include/gui/DisplayLuts.h` |
| BrightnessClamperController | `frameworks/base/services/core/java/com/android/server/display/brightness/clamper/BrightnessClamperController.java` |
| BrightnessRangeOverrideModifier | `frameworks/base/services/core/java/com/android/server/display/brightness/clamper/BrightnessRangeOverrideModifier.java` |
| BrightnessRangeOverrideRequest | `frameworks/base/core/java/android/hardware/display/BrightnessRangeOverrideRequest.java` |
| ColorFilterTintController | `frameworks/base/services/core/java/com/android/server/display/color/ColorFilterTintController.java` |
| LogicalDisplayEvent | `frameworks/base/services/core/java/com/android/server/display/LogicalDisplayEvent.java` |
| WirelessDisplaysInteractor | `frameworks/libs/systemui/displaylib/src/com/android/app/displaylib/wireless/domain/WirelessDisplaysInteractor.kt` |

