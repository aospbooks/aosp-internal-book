# Chapter 50: Settings App

The Settings app is the primary user-facing interface for configuring an Android
device.  It looks like a single monolithic application.  In reality it is a
carefully layered system of activities, fragments, preference controllers,
content providers, and search indexers.  These parts work together to present
hundreds of configurable options in a discoverable, searchable, and extensible
manner.
This chapter dissects the architecture of `packages/apps/Settings/` and its
companion service `frameworks/base/packages/SettingsProvider/`.  It traces every
layer from the homepage dashboard down to the persistent key-value store that
backs `Settings.System`, `Settings.Secure`, and `Settings.Global`.

---

## 50.1 Settings Architecture

### 50.1.1 Directory Layout

The Settings app source tree lives under `packages/apps/Settings/`.  Its top
level contains the usual Android project files:

```
packages/apps/Settings/
  Android.bp              # Soong build definition
  AndroidManifest.xml     # 200+ activity declarations
  res/                    # Layouts, drawables, XML preference screens
  res-export/             # Resources exported to other modules
  res-product/            # Product-overlay resources
  src/                    # Java/Kotlin sources
  tests/                  # Robolectric and instrumentation tests
  proguard.flags          # R8 keep rules
```

The `src/com/android/settings/` directory is organized into feature packages
that mirror the top-level categories a user sees:

| Package | Purpose |
|---------|---------|
| `homepage/` | Homepage activity, TopLevelSettings, contextual cards |
| `dashboard/` | DashboardFragment, CategoryManager, tile injection |
| `core/` | SettingsBaseActivity, BasePreferenceController, SubSettingLauncher |
| `development/` | Developer Options -- 100+ preference controllers |
| `search/` | Search indexing infrastructure |
| `network/` | Wi-Fi, Mobile data, Tethering |
| `connecteddevice/` | Bluetooth, NFC, USB |
| `display/` | Brightness, Dark theme, Display size |
| `sound/` | Volume, Ringtone, Do-Not-Disturb |
| `security/` | Screen lock, Encryption, Biometrics |
| `privacy/` | Permission manager, Safety center |
| `fuelgauge/` | Battery stats and battery saver |
| `applications/` | App info, Default apps, Special access |
| `system/` | Languages, Date/time, Reset |
| `deviceinfo/` | About phone, Build number, IMEI |
| `accessibility/` | TalkBack, Magnification, Captions |
| `accounts/` | Account sync, Add account |
| `notification/` | Notification channels, DND modes |
| `privatespace/` | Private space setup and management |
| `supervision/` | Supervision dashboard, PIN management, content filters |
| `appfunctions/` | Device-state AppFunction services that expose Settings to on-device agents |
| `activityembedding/` | Two-pane layout for large screens |
| `widget/` | Custom preference widgets |
| `slices/` | Settings Slices provider |
| `overlay/` | FeatureFactory for OEM customization |
| `spa/` | Settings Page Architecture (Compose-based UI, predates Catalyst) |
| `validation/` | `ApiContractModels.kt` and `settings_api.json` contract for Catalyst API gating |

In Android 17 a fourth presentation layer joins the activity/fragment,
dashboard tile, and SPA Compose stacks.  It is **Catalyst**, a declarative `*Screen.kt`
preference model annotated with `@ProvidePreferenceScreen`.  Over 300
`@ProvidePreferenceScreen` declarations across 270+ `*Screen.kt` files now use
it (including `PreferencesApiScreen` API contracts).  The same metadata also
feeds the AppFunctions "device state" surface (§50.14) and the build-time
`settings-api-registry/` validation lists.

The total source tree contains well over 1,000 Java/Kotlin files -- making the
Settings app one of the largest applications in AOSP.

### 50.1.2 Class Hierarchy Overview

The following diagram shows the inheritance chain from the Android framework's
`FragmentActivity` down to a concrete settings page.  Two examples are
`TopLevelSettings` (the homepage) and `DevelopmentSettingsDashboardFragment`
(Developer Options):

```mermaid
classDiagram
    class FragmentActivity {
        +onCreate(Bundle)
    }
    class SettingsBaseActivity {
        #CategoryMixin mCategoryMixin
        #CollapsingToolbarLayout mCollapsingToolbarLayout
        +setTileEnabled(ComponentName, boolean)
        +setTitle(CharSequence)
    }
    class SettingsActivity {
        +EXTRA_SHOW_FRAGMENT
        +EXTRA_SHOW_FRAGMENT_ARGUMENTS
        -DashboardFeatureProvider mDashboardFeatureProvider
        +getSwitchBar()
        +launchSettingFragment(String, Intent)
        #switchToFragment(String, Bundle, boolean, int, CharSequence)
        #isValidFragment(String)
    }
    class Settings {
        <<top-level activity>>
    }
    class SubSettings {
        <<sub-page host>>
    }
    class SettingsPreferenceFragment {
        +getMetricsCategory()
        +getPreferenceScreenResId()
    }
    class DashboardFragment {
        #mPreferenceControllers : Map
        +getCategoryKey()
        +refreshDashboardTiles(String)
        +createPreferenceControllers(Context)
        +use(Class~T~) T
    }
    class TopLevelSettings {
        +SEARCH_INDEX_DATA_PROVIDER
    }
    class DevelopmentSettingsDashboardFragment {
        +onCheckedChanged()
    }
    class RestrictedDashboardFragment {
        +setIfOnlyAvailableForAdmins(boolean)
    }

    FragmentActivity <|-- SettingsBaseActivity
    SettingsBaseActivity <|-- SettingsActivity
    SettingsActivity <|-- Settings
    SettingsActivity <|-- SubSettings
    SettingsPreferenceFragment <|-- DashboardFragment
    DashboardFragment <|-- TopLevelSettings
    DashboardFragment <|-- RestrictedDashboardFragment
    RestrictedDashboardFragment <|-- DevelopmentSettingsDashboardFragment
```

**Source file**: `packages/apps/Settings/src/com/android/settings/SettingsActivity.java`

### 50.1.3 SettingsBaseActivity -- The Foundation

Every page in the Settings app (except the homepage) is hosted by a subclass of
`SettingsBaseActivity`.  This class, defined in
`packages/apps/Settings/src/com/android/settings/core/SettingsBaseActivity.java`,
performs several critical setup tasks during `onCreate()`:

1. **Edge-to-edge layout**: Calls `Utils.setupEdgeToEdge(this)` to enable
   immersive window insets.

2. **Toolbar inflation**: Selects either the expressive Material 3 collapsing
   toolbar or the traditional collapsing toolbar based on the current theme:

    ```java
    // SettingsBaseActivity.java
    int resId = SettingsThemeHelper.isExpressiveTheme(getApplicationContext())
            ? EXPRESSIVE_LAYOUT_ID : COLLAPSING_LAYOUT_ID;
    super.setContentView(resId);
    ```

3. **CategoryMixin**: Initializes `CategoryMixin`, which manages dashboard
   category change notifications across the activity lifecycle.

4. **Overlay protection**: Adds `HideNonSystemOverlayMixin` to the lifecycle
   to block non-system overlays from capturing sensitive settings.

5. **Tile enable/disable**: Exposes `setTileEnabled(ComponentName, boolean)` for
   dynamically showing/hiding feature tiles based on hardware capabilities.

### 50.1.4 SettingsActivity -- The Fragment Host

`SettingsActivity` extends `SettingsBaseActivity` and serves as the container
activity for all settings fragments.  Its key responsibilities include:

**Fragment routing via Intent extras**:

```java
// SettingsActivity.java, lines 108-121
public static final String EXTRA_SHOW_FRAGMENT = ":settings:show_fragment";
public static final String EXTRA_SHOW_FRAGMENT_ARGUMENTS = ":settings:show_fragment_args";
public static final String EXTRA_FRAGMENT_ARG_KEY = ":settings:fragment_args_key";
```

When another app (or Settings itself) launches a specific settings page, it
puts the fully-qualified fragment class name in `EXTRA_SHOW_FRAGMENT`.
`SettingsActivity` then validates this fragment against the allowlist in
`SettingsGateway.ENTRY_FRAGMENTS` and instantiates it:

```java
// SettingsActivity.java
void launchSettingFragment(String initialFragmentName, Intent intent) {
    if (initialFragmentName != null) {
        // ...
        switchToFragment(initialFragmentName, initialArguments, true,
                mInitialTitleResId, mInitialTitle);
    } else {
        switchToFragment(TopLevelSettings.class.getName(), null, false,
                mInitialTitleResId, mInitialTitle);
    }
}
```

**Security validation** -- The `isValidFragment()` method checks the fragment
name against the `SettingsGateway.ENTRY_FRAGMENTS` array:

```java
// SettingsActivity.java
protected boolean isValidFragment(String fragmentName) {
    for (int i = 0; i < SettingsGateway.ENTRY_FRAGMENTS.length; i++) {
        if (SettingsGateway.ENTRY_FRAGMENTS[i].equals(fragmentName)) return true;
    }
    return false;
}
```

This is a security measure introduced in Android 4.4 (KitKat) to prevent
malicious apps from injecting arbitrary fragments via intent extras.

**Source file**: `packages/apps/Settings/src/com/android/settings/core/gateway/SettingsGateway.java`

The `SettingsGateway.ENTRY_FRAGMENTS` array contains over 220 fragment class
names -- every fragment that is permitted to be hosted inside `SettingsActivity`.

### 50.1.5 The Settings.java Stub Classes

The file `packages/apps/Settings/src/com/android/settings/Settings.java`
contains an extraordinary pattern: it defines 242 public static inner classes.
Most are empty stubs extending `SettingsActivity` (220 classes), while 22 extend
`SettingsActivity` subclasses (`CatalystSettingsActivity`, `BluetoothActivity`,
`DndBaseSettingsActivity`, and `NightDisplaySettingsActivity`). Some classes
also override hooks such as `getInitialFragmentName()` in
`Settings.BluetoothDashboardActivity` (`Settings.java:107-116`):

```java
// Settings.java
public static class BluetoothSettingsActivity extends SettingsActivity { /* empty */ }
public static class WifiSettingsActivity extends SettingsActivity { /* empty */ }
public static class DevelopmentSettingsActivity extends SettingsActivity { /* empty */ }
public static class DisplaySettingsActivity extends SettingsActivity { /* empty */ }
// ... 238 more inner classes
```

Each inner class is declared as a separate `<activity>` in
`AndroidManifest.xml` with metadata specifying which fragment to display.
This pattern allows each settings page to have its own `Intent` action and
`ComponentName` while sharing a single activity implementation.  The
`getStartingFragmentClass()` method in `SettingsActivity` resolves the fragment
class from the metadata:

```java
// SettingsActivity.java
private void getMetaData() {
    ActivityInfo ai = getPackageManager().getActivityInfo(getComponentName(),
            PackageManager.GET_META_DATA);
    if (ai == null || ai.metaData == null) return;
    mFragmentClass = ai.metaData.getString(META_DATA_KEY_FRAGMENT_CLASS);
    mHighlightMenuKey = ai.metaData.getString(META_DATA_KEY_HIGHLIGHT_MENU_KEY);
}
```

Some of the inner classes in `Settings.java` contain non-trivial logic.  For
instance, `SecurityDashboardActivity` redirects to SafetyCenter when it is
enabled, and `MobileNetworkActivity` handles intent conversion for SIM
subscriptions.

### 50.1.6 SettingsPreferenceFragment and PreferenceControllers

`SettingsPreferenceFragment` is the base class for all fragments that display
a `PreferenceScreen`.  It provides:

- Metrics reporting via `getMetricsCategory()`
- Help link support via `getHelpResource()`
- Highlight support for deep-linked preferences

The preference controller pattern is the primary mechanism for managing
individual setting items.  Each controller:

1. Extends `BasePreferenceController` (for XML-declared controllers) or
   `AbstractPreferenceController` (for code-declared controllers)

2. Declares an **availability status** via `getAvailabilityStatus()`
3. Manages state updates via `updateState(Preference)`
4. Handles click events via `handlePreferenceTreeClick(Preference)`

```java
// BasePreferenceController.java -- availability constants
public static final int AVAILABLE = 0;
public static final int AVAILABLE_UNSEARCHABLE = 1;
public static final int CONDITIONALLY_UNAVAILABLE = 2;
public static final int UNSUPPORTED_ON_DEVICE = 3;
public static final int DISABLED_FOR_USER = 4;
public static final int DISABLED_DEPENDENT_SETTING = 5;
```

Controllers can be declared in XML with the `settings:controller` attribute:

```xml
<SwitchPreferenceCompat
    android:key="wifi_calling"
    android:title="@string/wifi_calling_title"
    settings:controller="com.android.settings.network.telephony.WifiCallingPreferenceController"/>
```

At fragment creation time, `PreferenceControllerListHelper.getPreferenceControllersFromXml()`
parses the XML and instantiates each controller via reflection.

### 50.1.7 The SubSettingLauncher

Rather than creating raw intents, Settings pages use `SubSettingLauncher` to
navigate to sub-pages.  This builder class sets the fragment name, arguments,
metrics category, title, and user handle before creating the intent:

```java
new SubSettingLauncher(getContext())
    .setDestination(AdbWirelessDebuggingFragment.class.getName())
    .setSourceMetricsCategory(SettingsEnums.SETTINGS_ADB_WIRELESS)
    .launch();
```

### 50.1.8 Lifecycle Flow

The complete lifecycle of loading a settings page is:

```mermaid
sequenceDiagram
    participant User
    participant SettingsActivity
    participant SettingsGateway
    participant DashboardFragment
    participant PreferenceController
    participant PreferenceScreen

    User->>SettingsActivity: startActivity(Intent)
    SettingsActivity->>SettingsActivity: getMetaData() -- resolve fragment class
    SettingsActivity->>SettingsGateway: isValidFragment(fragmentName)
    SettingsGateway-->>SettingsActivity: true
    SettingsActivity->>DashboardFragment: switchToFragment()
    DashboardFragment->>DashboardFragment: onAttach() -- create controllers
    DashboardFragment->>PreferenceController: createInstance() via reflection
    DashboardFragment->>DashboardFragment: onCreatePreferences()
    DashboardFragment->>PreferenceScreen: addPreferencesFromResource(xmlResId)
    DashboardFragment->>PreferenceController: displayPreference(screen)
    DashboardFragment->>DashboardFragment: refreshDashboardTiles()
    DashboardFragment->>DashboardFragment: updatePreferenceStates()
    DashboardFragment->>PreferenceController: updateState(preference)
    PreferenceController-->>PreferenceScreen: set summary, enabled, visible
    PreferenceScreen-->>User: Rendered preference list
```

---

## 50.2 Dashboard and Categories

### 50.2.1 What is a Dashboard?

In Settings terminology, a "dashboard" is a `PreferenceScreen` that combines
two sources of preference items:

1. **Static preferences** -- defined in an XML resource file (e.g.,
   `res/xml/top_level_settings.xml`).

2. **Dynamic tiles** -- injected at runtime from other apps or system
   components that declare matching `<intent-filter>` categories.

`DashboardFragment` is the abstract base class that orchestrates this merging.

**Source file**: `packages/apps/Settings/src/com/android/settings/dashboard/DashboardFragment.java`

### 50.2.2 DashboardFragment Internals

The `DashboardFragment` class extends `SettingsPreferenceFragment` and
implements several interfaces:

```java
public abstract class DashboardFragment extends SettingsPreferenceFragment
        implements CategoryListener, Indexable,
        PreferenceGroup.OnExpandButtonClickListener,
        BasePreferenceController.UiBlockListener {
```

Its core data structures are:

| Field | Type | Purpose |
|-------|------|---------|
| `mPreferenceControllers` | `Map<Class, List<AbstractPreferenceController>>` | All controllers, indexed by class |
| `mControllers` | `List<AbstractPreferenceController>` | Flat list of all controllers |
| `mDashboardTilePrefKeys` | `ArrayMap<String, List<DynamicDataObserver>>` | Keys of injected tiles with their data observers |
| `mBlockerController` | `UiBlockerController` | Coordinates async UI-blocking controllers |

The key lifecycle methods:

**`onAttach(Context)`** -- Creates preference controllers from two sources:

```java
// DashboardFragment.java
@Override
public void onAttach(Context context) {
    super.onAttach(context);
    // Load controllers from code (subclass override)
    final List<AbstractPreferenceController> controllersFromCode =
            createPreferenceControllers(context);
    // Load controllers from XML definition
    final List<BasePreferenceController> controllersFromXml =
            PreferenceControllerListHelper.getPreferenceControllersFromXml(
                context, getPreferenceScreenResId());
    // Filter duplicates
    final List<BasePreferenceController> uniqueControllerFromXml =
            PreferenceControllerListHelper.filterControllers(
                controllersFromXml, controllersFromCode);
    // Wire up with lifecycle
    uniqueControllerFromXml.forEach(controller -> {
        if (controller instanceof LifecycleObserver) {
            lifecycle.addObserver((LifecycleObserver) controller);
        }
    });
}
```

**`onCreatePreferences()`** -- Inflates the XML preference screen and
performs initial display:

```java
@Override
public void onCreatePreferences(Bundle savedInstanceState, String rootKey) {
    checkUiBlocker(mControllers);
    refreshAllPreferences(getLogTag());
}
```

**`refreshDashboardTiles()`** -- Queries the `DashboardFeatureProvider` for
tiles matching the fragment's category key and adds, updates, or removes
them from the `PreferenceScreen`.

### 50.2.3 Category Keys and the Registry

Each dashboard fragment is associated with a **category key** via the
`DashboardFragmentRegistry.PARENT_TO_CATEGORY_KEY_MAP`:

```java
// DashboardFragmentRegistry.java
static {
    PARENT_TO_CATEGORY_KEY_MAP = new ArrayMap<>();
    PARENT_TO_CATEGORY_KEY_MAP.put(
        TopLevelSettings.class.getName(), CategoryKey.CATEGORY_HOMEPAGE);
    PARENT_TO_CATEGORY_KEY_MAP.put(
        NetworkDashboardFragment.class.getName(), CategoryKey.CATEGORY_NETWORK);
    PARENT_TO_CATEGORY_KEY_MAP.put(
        ConnectedDeviceDashboardFragment.class.getName(), CategoryKey.CATEGORY_CONNECT);
    PARENT_TO_CATEGORY_KEY_MAP.put(
        DevelopmentSettingsDashboardFragment.class.getName(),
        CategoryKey.CATEGORY_SYSTEM_DEVELOPMENT);
    // ... 30+ mappings
}
```

**Source file**: `packages/apps/Settings/src/com/android/settings/dashboard/DashboardFragmentRegistry.java`

The complete set of category keys for the Settings homepage includes:

| Category Key | Host Fragment | Dashboard Page |
|-------------|---------------|----------------|
| `CATEGORY_HOMEPAGE` | `TopLevelSettings` | Main Settings screen |
| `CATEGORY_NETWORK` | `NetworkDashboardFragment` | Network & internet |
| `CATEGORY_CONNECT` | `ConnectedDeviceDashboardFragment` | Connected devices |
| `CATEGORY_APPS` | `AppDashboardFragment` | Apps |
| `CATEGORY_BATTERY` | `PowerUsageSummary` | Battery |
| `CATEGORY_DISPLAY` | `DisplaySettings` | Display |
| `CATEGORY_SOUND` | `SoundSettings` | Sound & vibration |
| `CATEGORY_STORAGE` | `StorageDashboardFragment` | Storage |
| `CATEGORY_SECURITY` | `SecuritySettings` | Security |
| `CATEGORY_ACCOUNT` | `AccountDashboardFragment` | Passwords & accounts |
| `CATEGORY_SYSTEM` | `SystemDashboardFragment` | System |
| `CATEGORY_SYSTEM_DEVELOPMENT` | `DevelopmentSettingsDashboardFragment` | Developer options |
| `CATEGORY_PRIVACY` | `PrivacyDashboardFragment` | Privacy |
| `CATEGORY_NOTIFICATIONS` | `ConfigureNotificationSettings` | Notifications |
| `CATEGORY_EMERGENCY` | `EmergencyDashboardFragment` | Emergency |

A reverse mapping (`CATEGORY_KEY_TO_PARENT_MAP`) allows the search system to
determine which fragment hosts a given category.

### 50.2.4 Tile Injection Mechanism

Third-party apps and system components can inject tiles into any dashboard by
declaring an `<activity>` with the appropriate `<intent-filter>` in their
manifest:

```xml
<activity android:name=".MySettingsActivity">
    <intent-filter>
        <action android:name="com.android.settings.action.EXTRA_SETTINGS"/>
        <category android:name="com.android.settings.category.ia.homepage"/>
    </intent-filter>
    <meta-data
        android:name="com.android.settings.title"
        android:resource="@string/my_tile_title"/>
    <meta-data
        android:name="com.android.settings.summary"
        android:resource="@string/my_tile_summary"/>
    <meta-data
        android:name="com.android.settings.icon"
        android:resource="@drawable/ic_my_tile"/>
</activity>
```

#### Tile injection flow

```mermaid
flowchart TD
    A[PackageManager scans intents] --> B[TileUtils.getCategories]
    B --> C[CategoryManager groups tiles by category key]
    C --> D[DashboardFragment.refreshDashboardTiles]
    D --> E{Tile already in screen?}
    E -- Yes --> F[Rebind preference to tile]
    E -- No --> G[Create new Preference]
    G --> H[bindPreferenceToTileAndGetObservers]
    H --> I[Set title, summary, icon, click handler]
    I --> J[Add to PreferenceScreen]
    F --> K[Register DynamicDataObservers]
    J --> K
    K --> L[Tile visible to user]
```

### 50.2.5 DashboardFeatureProviderImpl

The `DashboardFeatureProviderImpl` class (source:
`packages/apps/Settings/src/com/android/settings/dashboard/DashboardFeatureProviderImpl.java`)
provides the concrete implementation for tile management.  Its key method is
`bindPreferenceToTileAndGetObservers()`, which:

1. Sets the preference key from the tile
2. Binds the title (static or dynamic via content URI)
3. Binds the summary (static or dynamic via content URI)
4. Binds the switch state if the tile declares a switch URI
5. Binds the icon (static, from content URI, or from the raw icon provider)
6. Sets the click handler for navigation or profile selection

Dynamic content is fetched by registering `DynamicDataObserver` instances that
watch content URIs.  When the backing data changes, the observer triggers a
background fetch and posts the result to the main thread:

```java
// DashboardFeatureProviderImpl.java
private void refreshSummary(Uri uri, Preference preference, DynamicDataObserver observer) {
    ThreadUtils.postOnBackgroundThread(() -> {
        final Map<String, IContentProvider> providerMap = new ArrayMap<>();
        final String summaryFromUri = TileUtils.getTextFromUri(
                mContext, uri, providerMap, META_DATA_PREFERENCE_SUMMARY);
        if (!TextUtils.equals(summaryFromUri, preference.getSummary())) {
            observer.post(() -> preference.setSummary(summaryFromUri));
        }
    });
}
```

### 50.2.6 The Homepage: TopLevelSettings

The top-level Settings screen is displayed by `TopLevelSettings`, which extends
`DashboardFragment`.  Its XML layout is defined in
`packages/apps/Settings/res/xml/top_level_settings.xml`.

The homepage is organized into `PreferenceCategory` groups:

| Category | Tiles |
|----------|-------|
| Accounts | Injected user account tiles |
| Connectivity | Network & internet, Connected devices |
| Personalise | Apps, Notifications, Sound, Display, Wallpaper, Priority modes, Communal |
| System Info | Storage, Battery, System, About device |
| Security & Privacy | Safety Center, Security, Privacy, Location, Accounts, Emergency |
| Support | Accessibility, Tips & support |

Each tile is a `HomepagePreference` widget with a `settings:controller` and a
`settings:highlightableMenuKey` for two-pane highlighting:

```xml
<com.android.settings.widget.HomepagePreference
    android:fragment="com.android.settings.network.NetworkDashboardFragment"
    android:icon="@drawable/ic_settings_wireless_filled"
    android:key="top_level_network"
    android:title="@string/network_dashboard_title"
    android:summary="@string/summary_placeholder"
    settings:highlightableMenuKey="@string/menu_key_network"
    settings:controller="com.android.settings.network.TopLevelNetworkEntryPreferenceController"/>
```

### 50.2.7 Conditional Tile Visibility

`SettingsActivity.doUpdateTilesList()` dynamically enables or disables tiles
based on hardware capabilities and user state:

```java
// SettingsActivity.java
private void doUpdateTilesList() {
    PackageManager pm = getPackageManager();
    final boolean isAdmin = um.isAdminUser();

    somethingChanged = setTileEnabled(changedList,
            new ComponentName(packageName, WifiSettingsActivity.class.getName()),
            pm.hasSystemFeature(PackageManager.FEATURE_WIFI), isAdmin)
            || somethingChanged;

    somethingChanged = setTileEnabled(changedList,
            new ComponentName(packageName,
                Settings.BluetoothSettingsActivity.class.getName()),
            pm.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH), isAdmin)
            || somethingChanged;

    somethingChanged = setTileEnabled(changedList,
            new ComponentName(packageName,
                Settings.PowerUsageSummaryActivity.class.getName()),
            mBatteryPresent, isAdmin)
            || somethingChanged;
    // ...
}
```

For restricted (non-admin) users, only the fragments listed in
`SettingsGateway.SETTINGS_FOR_RESTRICTED` remain accessible.

---

## 50.3 Developer Options

### 50.3.1 The 7-Tap Easter Egg

Developer Options is hidden by default.  To reveal them, the user must tap the
"Build number" preference 7 times in the "About phone" screen.  This is
implemented in `BuildNumberPreferenceController`:

**Source file**: `packages/apps/Settings/src/com/android/settings/deviceinfo/BuildNumberPreferenceController.java`

```java
// BuildNumberPreferenceController.java
static final int TAPS_TO_BE_A_DEVELOPER = 7;

@Override
public void onStart() {
    mDevHitCountdown = DevelopmentSettingsEnabler.isDevelopmentSettingsEnabled(mContext)
            ? -1 : TAPS_TO_BE_A_DEVELOPER;
}

@Override
public boolean handlePreferenceTreeClick(Preference preference) {
    if (mDevHitCountdown > 0) {
        mDevHitCountdown--;
        if (mDevHitCountdown == 0 && !mProcessingLastDevHit) {
            mDevHitCountdown++;
            // Confirm device credentials before enabling
            mProcessingLastDevHit = builder
                    .setRequestCode(REQUEST_CONFIRM_PASSWORD_FOR_DEV_PREF)
                    .setTitle(title)
                    .show();
            if (!mProcessingLastDevHit) {
                enableDevelopmentSettings();
            }
        } else if (mDevHitCountdown > 0
                && mDevHitCountdown < (TAPS_TO_BE_A_DEVELOPER - 2)) {
            mDevHitToast = Toast.makeText(mContext,
                    StringUtil.getIcuPluralsString(mContext, mDevHitCountdown,
                            R.string.show_dev_countdown),
                    Toast.LENGTH_SHORT);
            mDevHitToast.show();
        }
    }
    return true;
}
```

#### Developer options unlock flow

```mermaid
flowchart TD
    A[User taps Build Number] --> B{mDevHitCountdown > 0?}
    B -- Yes --> C[Decrement counter]
    C --> D{Counter == 0?}
    D -- Yes --> E{Password confirmation needed?}
    E -- Yes --> F[ChooseLockSettingsHelper.show]
    F --> G{Password confirmed?}
    G -- Yes --> H{Biometric identity check needed?}
    H -- Yes --> I[BiometricPrompt]
    I --> J{Biometric OK?}
    J -- Yes --> K[enableDevelopmentSettings]
    H -- No --> K
    G -- No --> L[Cancelled]
    E -- No --> K
    D -- No --> M{Counter < 5?}
    M -- Yes --> N[Show toast: N steps to developer]
    M -- No --> O[Continue silently]
    B -- No --> P[Show already a developer toast]
    K --> Q[DevelopmentSettingsEnabler.setDevelopmentSettingsEnabled true]
    Q --> R[Settings.Global.DEVELOPMENT_SETTINGS_ENABLED = 1]
    R --> S[Developer options visible in System settings]
```

Once enabled, the method writes to `Settings.Global.DEVELOPMENT_SETTINGS_ENABLED`.
Before showing the lock-screen confirmation prompt, `handleCountdown()`
(`packages/apps/Settings/src/com/android/settings/deviceinfo/BuildNumberPreferenceController.java:221-237`)
checks `Flags.unknownCallDeveloperOptionsBlocking()`
(`aconfig/settings_sensitive_actions_blocking.aconfig:5`, enabled in `cp4a`).
When active, it queries `EnhancedConfirmationManager.isRestricted(...)` for
`Settings.Global.DEVELOPMENT_SETTINGS_ENABLED` (such as during an unknown call).
If restricted, it opens `createRestrictedSettingDialogIntent(...)` and resets
`mDevHitCountdown` to `TAPS_TO_BE_A_DEVELOPER`.

```java
// BuildNumberPreferenceController.java
private void enableDevelopmentSettings() {
    mDevHitCountdown = 0;
    DevelopmentSettingsEnabler.setDevelopmentSettingsEnabled(mContext, true);
    mDevHitToast = Toast.makeText(mContext, R.string.show_dev_on, Toast.LENGTH_LONG);
    mDevHitToast.show();
    FeatureFactory.getFeatureFactory().getSearchFeatureProvider()
            .sendPreIndexIntent(mContext);
}
```

### 50.3.2 DevelopmentSettingsDashboardFragment

The main developer options fragment lives at
`packages/apps/Settings/src/com/android/settings/development/DevelopmentSettingsDashboardFragment.java`.

It extends `RestrictedDashboardFragment` (which adds admin-user gating) and
implements a long list of dialog host interfaces:

```java
@SearchIndexable(forTarget = SearchIndexable.ALL & ~SearchIndexable.ARC)
public class DevelopmentSettingsDashboardFragment extends RestrictedDashboardFragment
        implements OnCheckedChangeListener, OemUnlockDialogHost, AdbDialogHost,
        AdbClearKeysDialogHost, LogPersistDialogHost,
        NfcRebootDialog.OnNfcRebootDialogConfirmedListener {
```

The fragment manages a primary **master switch** (`SettingsMainSwitchBar`) at the
top of the screen.  Toggling it on shows the enable-warning dialog.  Toggling it
off either disables immediately or shows a reboot-required dialog if Bluetooth
hardware offload settings have been changed.

### 50.3.3 Developer Option Categories

The developer options page contains over 100 individual preferences, managed by
dedicated `PreferenceController` classes in
`packages/apps/Settings/src/com/android/settings/development/`.

Here is a categorized overview of the most important options:

#### Debugging

| Controller | Setting | Effect |
|-----------|---------|--------|
| `AdbPreferenceController` | USB debugging | Enables `adbd` for development over USB |
| `AdbWirelessDebuggingPreferenceController` | Wireless debugging | ADB over Wi-Fi with pairing |
| `ClearAdbKeysPreferenceController` | Revoke USB debugging authorisations | Clears the authorized RSA key whitelist |
| `MockLocationAppPreferenceController` | Select mock location app | Allows an app to inject fake GPS data |
| `WaitForDebuggerPreferenceController` | Wait for debugger | Pauses app launch until JDWP debugger connects |
| `SelectDebugAppPreferenceController` | Select debug app | Designates the app to debug |
| `VerifyAppsOverUsbPreferenceController` | Verify apps over USB | Scans sideloaded apps for safety |
| `StrictModePreferenceController` | Strict mode enabled | Flashes the screen on main-thread violations |
| `BugReportPreferenceController` | Take bug report | Triggers `dumpstate` |

#### Drawing / GPU

| Controller | Setting | Effect |
|-----------|---------|--------|
| `ShowLayoutBoundsPreferenceController` | Show layout bounds | Draws clip bounds, margins, padding |
| `ShowKeyPressesPreferenceController` | Show key presses | Highlights keyboard interactions |
| `DebugGpuOverdrawPreferenceController` | Debug GPU overdraw | Colour-codes overlapping draws |
| `ProfileGpuRenderingPreferenceController` | Profile GPU rendering | Shows bars per frame |
| `ForceMSAAPreferenceController` | Force 4x MSAA | Anti-aliasing in OpenGL ES 2.0 apps |
| `HardwareLayersUpdatesPreferenceController` | Show hardware layers updates | Flashes green on HW layer updates |
| `HardwareOverlaysPreferenceController` | Disable HW overlays | Forces GPU composition |
| `GpuViewUpdatesPreferenceController` | Show GPU view updates | Flashes on window redraw |
| `ShowSurfaceUpdatesPreferenceController` | Show surface updates | SurfaceFlinger overlay |

#### Animation

| Controller | Setting | Effect |
|-----------|---------|--------|
| `WindowAnimationScalePreferenceController` | Window animation scale | 0.5x - 10x or disabled |
| `TransitionAnimationScalePreferenceController` | Transition animation scale | 0.5x - 10x or disabled |
| `AnimatorDurationScalePreferenceController` | Animator duration scale | 0.5x - 10x or disabled |

These three settings write to `Settings.Global.WINDOW_ANIMATION_SCALE`,
`Settings.Global.TRANSITION_ANIMATION_SCALE`, and
`Settings.Global.ANIMATOR_DURATION_SCALE` respectively.

#### Networking

| Controller | Setting | Effect |
|-----------|---------|--------|
| `MobileDataAlwaysOnPreferenceController` | Mobile data always active | Keeps mobile data up when Wi-Fi is active |
| `TetheringHardwareAccelPreferenceController` | Tethering hardware acceleration | Enables or disables hardware NAT |
| `WifiVerboseLoggingPreferenceController` | Wi-Fi verbose logging | Increase Wi-Fi log level |
| `WifiScanThrottlingPreferenceController` | Wi-Fi scan throttling | Limits background scans |

#### System

| Controller | Setting | Effect |
|-----------|---------|--------|
| `StayAwakePreferenceController` | Stay awake | Screen never sleeps while charging |
| `OemUnlockPreferenceController` | OEM unlocking | Allows bootloader unlock |
| `LocalTerminalPreferenceController` | Linux terminal | Enables embedded terminal |
| `KeepActivitiesPreferenceController` | Don't keep activities | Destroys every activity on leave |
| `BackgroundProcessLimitPreferenceController` | Background process limit | 0-4 or standard limit |
| `LogdSizePreferenceController` | Logger buffer sizes | Off, 64K, 256K, 1M, 4M, or 8M per log buffer |

#### Bluetooth

| Controller | Setting | Effect |
|-----------|---------|--------|
| `BluetoothCodecListPreferenceController` | Bluetooth audio codec | SBC, AAC, aptX, LDAC |
| `BluetoothSampleRateDialogPreferenceController` | Sample rate | 44.1 / 48 / 88.2 / 96 kHz |
| `BluetoothBitPerSampleDialogPreferenceController` | Bits per sample | 16 / 24 / 32 |
| `BluetoothA2dpHwOffloadPreferenceController` | Disable BT A2DP HW offload | Force software encoding |
| `BluetoothLeAudioHwOffloadPreferenceController` | Disable BT LE audio HW offload | Force software for LE audio |
| `BluetoothSnoopLogPreferenceController` | Enable Bluetooth HCI snoop log | Full / filtered / disabled |

### 50.3.4 How Developer Options are Gated

Developer options are globally gated by `Settings.Global.DEVELOPMENT_SETTINGS_ENABLED`.
The fragment checks this at startup:

```java
// DevelopmentSettingsDashboardFragment.java
@Override
public void onCreate(Bundle icicle) {
    super.onCreate(icicle);
    if (!um.isAdminUser()) {
        Toast.makeText(context, R.string.dev_settings_available_to_admin_only_warning,
                Toast.LENGTH_SHORT).show();
        finish();
    } else if (!DevelopmentSettingsEnabler.isDevelopmentSettingsEnabled(context)) {
        Toast.makeText(context, R.string.dev_settings_disabled_warning,
                Toast.LENGTH_SHORT).show();
        finish();
    }
}
```

Additionally, the fragment registers a `ContentObserver` on the setting URI to
detect external changes (such as `adb shell settings put global
development_settings_enabled 0`) and auto-disables if needed:

```java
// DevelopmentSettingsDashboardFragment.java
private final ContentObserver mDeveloperSettingsObserver = new ContentObserver(...) {
    @Override
    public void onChange(boolean selfChange, Uri uri) {
        final boolean developmentEnabledState =
                DevelopmentSettingsEnabler.isDevelopmentSettingsEnabled(activity);
        final boolean switchState = mSwitchBar.isChecked();
        if (developmentEnabledState != switchState) {
            if (!developmentEnabledState) {
                disableDeveloperOptions();
                activity.runOnUiThread(() -> finishFragment());
            }
        }
    }
};
```

### 50.3.5 SystemProperties Integration

Many developer options write to both `Settings.Global` / `Settings.Secure` and
to `SystemProperties`.  The fragment registers a system-property change
callback:

```java
SystemProperties.addChangeCallback(mSystemPropertiesChanged);
```

When a system property changes, the callback triggers `updatePreferenceStates()`
on the UI thread to refresh all preference summaries and states.

After toggling developer options on or off, the fragment calls
`SystemPropPoker.getInstance().poke()` to notify all system services that
properties have changed.

### 50.3.6 Desktop Experience Developer Toggles

Android 17 promotes the connected-display / desktop-windowing work that began as
flag-only experiments into first-class developer toggles.  The controllers live
in their own subpackage,
`packages/apps/Settings/src/com/android/settings/development/desktopexperience/`,
and are registered alongside the other window-management controllers in
`DevelopmentSettingsDashboardFragment.buildPreferenceControllers()`:

```java
// DevelopmentSettingsDashboardFragment.java
controllers.add(new FreeformWindowsPreferenceController(context, fragment));
controllers.add(new DesktopModePreferenceController(context, fragment));
controllers.add(new DesktopModeSecondaryDisplayPreferenceController(context, fragment));
controllers.add(new DesktopExperiencePreferenceController(context, fragment));
```

Each writes to a `Settings.Global` development key:

| Controller | Global key written | Effect |
|-----------|--------------------|--------|
| `FreeformWindowsPreferenceController` | `DEVELOPMENT_ENABLE_FREEFORM_WINDOWS_SUPPORT` | Legacy freeform-window override |
| `DesktopModePreferenceController` | `DEVELOPMENT_OVERRIDE_DESKTOP_MODE_FEATURES` | Force desktop windowing on the built-in display |
| `DesktopModeSecondaryDisplayPreferenceController` | `DEVELOPMENT_FORCE_DESKTOP_MODE_ON_EXTERNAL_DISPLAYS` | Force desktop mode on connected external displays |
| `DesktopExperiencePreferenceController` | `DEVELOPMENT_OVERRIDE_DESKTOP_EXPERIENCE_FEATURES` | Master override for the bundled desktop-experience feature set |

The two newer overrides do not use a plain on/off integer.  They store an
`android.window.DesktopModeFlags.ToggleOverride` value -- `OVERRIDE_UNSET`,
`OVERRIDE_OFF`, or `OVERRIDE_ON`.  So the toggle can express "leave the
build default alone" as a distinct state from explicitly forcing the feature on
or off.  `DesktopExperiencePreferenceController` reads `DesktopState` (from
`com.android.wm.shell.shared.desktopmode`) to decide whether the toggle is even
applicable.  A change to the desktop feature set requires reinitializing
window-management state.  So the controller implements
`RebootConfirmationDialogHost` and prompts for a reboot after the value changes.

---

## 50.4 Settings Provider

### 50.4.1 Overview

The `SettingsProvider` is a `ContentProvider` that serves as the persistent
storage backend for all system settings.  It is one of the first providers
initialized during boot and runs in the `system_server` process.

**Source file**: `frameworks/base/packages/SettingsProvider/src/com/android/providers/settings/SettingsProvider.java`

As the source documentation states:

> This class is a content provider that publishes the system settings.
> It can be accessed via the content provider APIs or via custom call
> commands.  The latter is a bit faster and is the preferred way to access
> the platform settings.

### 50.4.2 The Three Namespaces

Settings are divided into three namespaces, each with different access
controls and scoping:

| Namespace | Class | Scope | Permission | Examples |
|-----------|-------|-------|------------|----------|
| **System** | `Settings.System` | Per-user, per-device | `WRITE_SETTINGS` (app-op special access) | Ring volume, screen brightness, font size |
| **Secure** | `Settings.Secure` | Per-user, per-device | Signature-level | Location mode, accessibility services, default input method |
| **Global** | `Settings.Global` | All users, device-wide | Signature-level | Airplane mode, development settings enabled, ADB enabled |

There are also two additional internal namespaces:

| Namespace | Purpose |
|-----------|---------|
| `SSAID` | Per-app unique IDs (`Settings.Secure.ANDROID_ID`) |
| `Config` | `DeviceConfig` flags (feature flags, server-pushed experiments) |

The provider defines table constants for each:

```java
// SettingsProvider.java
public static final String TABLE_SYSTEM = "system";
public static final String TABLE_SECURE = "secure";
public static final String TABLE_GLOBAL = "global";
public static final String TABLE_SSAID = "ssaid";
public static final String TABLE_CONFIG = "config";
```

### 50.4.3 Storage Mechanism

Settings are **not** stored in SQLite despite the legacy table names.  Modern
Android uses `SettingsState`, which stores each namespace as an XML file:

```
/data/system/users/<userId>/settings_system.xml
/data/system/users/<userId>/settings_secure.xml
/data/system/users/0/settings_global.xml
```

Each setting is a key-value pair, stored as:

```xml
<setting id="42" name="screen_brightness" value="128"
    package="com.android.settings" defaultValue="128"
    defaultSysSet="true" tag="" />
```

Settings are loaded synchronously on provider creation and persisted
asynchronously on mutation.  Critical settings (such as `DEVICE_PROVISIONED`)
are persisted synchronously:

```java
// SettingsProvider.java
private static final Set<String> CRITICAL_GLOBAL_SETTINGS = new ArraySet<>();
static {
    CRITICAL_GLOBAL_SETTINGS.add(Settings.Global.DEVICE_PROVISIONED);
}

private static final Set<String> CRITICAL_SECURE_SETTINGS = new ArraySet<>();
static {
    CRITICAL_SECURE_SETTINGS.add(Settings.Secure.USER_SETUP_COMPLETE);
}
```

### 50.4.4 The Call Method API

While `SettingsProvider` implements the standard `ContentProvider` query/insert
interface, the preferred access path is the `call()` method, which avoids
cursor overhead.  The `call()` method dispatches on method strings:

```java
// SettingsProvider.java
@Override
public Bundle call(String method, String name, Bundle args) {
    switch (method) {
        case Settings.CALL_METHOD_GET_GLOBAL -> {
            Setting setting = getGlobalSetting(name);
            return packageValueForCallResult(...);
        }
        case Settings.CALL_METHOD_GET_SECURE -> {
            Setting setting = getSecureSetting(name, requestingUserId, callingDeviceId);
            return packageValueForCallResult(...);
        }
        case Settings.CALL_METHOD_GET_SYSTEM -> {
            Setting setting = getSystemSetting(name, requestingUserId, callingDeviceId);
            return packageValueForCallResult(...);
        }
        case Settings.CALL_METHOD_PUT_GLOBAL -> {
            insertGlobalSetting(name, value, tag, makeDefault, requestingUserId, ...);
        }
        case Settings.CALL_METHOD_PUT_SECURE -> {
            insertSecureSetting(name, value, tag, makeDefault, requestingUserId, ...);
        }
        case Settings.CALL_METHOD_PUT_SYSTEM -> {
            insertSystemSetting(name, value, requestingUserId, overrideableByRestore);
        }
        // DELETE, RESET, LIST methods...
    }
}
```

### 50.4.5 Settings Migration

Settings move between namespaces across Android versions.  The provider
maintains static sets that track these migrations:

```java
// SettingsProvider.java
static final Set<String> sSecureMovedToGlobalSettings = new ArraySet<>();
static {
    Settings.Secure.getMovedToGlobalSettings(sSecureMovedToGlobalSettings);
}

static final Set<String> sSystemMovedToGlobalSettings = new ArraySet<>();
static {
    Settings.System.getMovedToGlobalSettings(sSystemMovedToGlobalSettings);
}

static final Set<String> sSystemMovedToSecureSettings = new ArraySet<>();
static {
    Settings.System.getMovedToSecureSettings(sSystemMovedToSecureSettings);
}
```

When a client queries `Settings.System` for a key that has been moved to
`Settings.Global`, the provider transparently redirects the query.

### 50.4.6 Content Observer Pattern

The `Settings` API provides a change-notification mechanism through
`ContentObserver`.  Any component can register to watch a specific setting:

```java
// Registering a content observer
ContentResolver cr = context.getContentResolver();
Uri uri = Settings.System.getUriFor(Settings.System.SCREEN_BRIGHTNESS);
cr.registerContentObserver(uri, false, new ContentObserver(handler) {
    @Override
    public void onChange(boolean selfChange) {
        int brightness = Settings.System.getInt(cr,
            Settings.System.SCREEN_BRIGHTNESS, 128);
        // React to brightness change
    }
});
```

The notification flow:

```mermaid
sequenceDiagram
    participant App as Settings App
    participant SP as SettingsProvider
    participant SS as SettingsState
    participant CR as ContentResolver
    participant Obs as ContentObserver

    App->>SP: call("PUT_SYSTEM", "screen_brightness", 200)
    SP->>SS: insertSettingLocked("screen_brightness", "200")
    SS->>SS: persistToXml (async)
    SP->>CR: notifyChange(uri)
    CR->>Obs: onChange(selfChange=false)
    Obs->>SP: call("GET_SYSTEM", "screen_brightness")
    SP-->>Obs: Bundle("value" = "200")
```

### 50.4.7 Validation

`Settings.System` values are validated using a framework of `Validator`
classes to prevent apps from writing invalid data:

```java
// SettingsProvider uses SystemSettingsValidators
import android.provider.settings.validators.SystemSettingsValidators;
import android.provider.settings.validators.Validator;
```

For example, `SCREEN_BRIGHTNESS` is validated to make sure it falls within the
hardware-supported range.  `Settings.Global` and `Settings.Secure` do not
undergo validation because they are only writable by privileged callers.

### 50.4.8 Per-User and Per-Device Settings

`Settings.System` and `Settings.Secure` are per-user: each Android user profile
has its own set of values.  `Settings.Global` is device-wide and stored under
user 0.

Starting with Android 14, settings also support per-virtual-device scoping.
When a setting is queried from a virtual device context, the provider first
checks for a device-specific override, falling back to the default device:

```java
// SettingsProvider.java, call() method
case Settings.CALL_METHOD_GET_SECURE -> {
    Setting setting = getSecureSetting(name, requestingUserId, callingDeviceId);
    if (callingDeviceId != Context.DEVICE_ID_DEFAULT
            && (setting == null || setting.isNull())) {
        setting = getSecureSetting(name, requestingUserId, Context.DEVICE_ID_DEFAULT);
    }
    return packageValueForCallResult(...);
}
```

### 50.4.9 Common Settings Reference

A quick reference for the most commonly used settings:

| Namespace | Key | Type | Description |
|-----------|-----|------|-------------|
| System | `screen_brightness` | int | Manual brightness (0-255) |
| System | `screen_brightness_mode` | int | 0=manual, 1=auto |
| System | `font_scale` | float | Display font scaling factor |
| System | `ringtone` | string | Default ringtone URI |
| Secure | `android_id` | string | Per-app unique device ID |
| Secure | `enabled_accessibility_services` | string | Colon-separated list of accessibility services |
| Secure | `location_mode` | int | Location access mode |
| Secure | `default_input_method` | string | Component name of the current IME |
| Global | `airplane_mode_on` | int | 0=off, 1=on |
| Global | `development_settings_enabled` | int | 0=hidden, 1=shown |
| Global | `adb_enabled` | int | 0=disabled, 1=enabled |
| Global | `window_animation_scale` | float | Window animation speed multiplier |
| Global | `transition_animation_scale` | float | Activity transition speed multiplier |
| Global | `animator_duration_scale` | float | ValueAnimator speed multiplier |
| Global | `device_provisioned` | int | 0=setup wizard pending, 1=provisioned |

---

## 50.5 Search and Indexing

### 50.5.1 Why Settings Search is Complex

The Settings app contains hundreds of individual preferences spread across
dozens of fragments.  Making all of these searchable requires an indexing
system that can:

1. Parse every XML preference screen to extract titles, summaries, and keys
2. Collect raw data from programmatically created preferences
3. Index injected tiles from third-party apps
4. Track which preferences are currently unavailable (non-indexable keys)
5. Provide this data to the Settings Intelligence app for ranking and display

### 50.5.2 The @SearchIndexable Annotation

Every fragment that participates in search is annotated with
`@SearchIndexable`:

```java
@SearchIndexable
public class MyDeviceInfoFragment extends DashboardFragment { ... }

@SearchIndexable(forTarget = SearchIndexable.ALL & ~SearchIndexable.ARC)
public class DevelopmentSettingsDashboardFragment extends RestrictedDashboardFragment { ... }
```

This annotation is processed at compile time by the Settings search annotation
processor, which generates a registry of all indexable classes.

### 50.5.3 BaseSearchIndexProvider

Each indexable fragment declares a `public static final BaseSearchIndexProvider
SEARCH_INDEX_DATA_PROVIDER` field.  This provider implements the
`Indexable.SearchIndexProvider` interface:

**Source file**: `packages/apps/Settings/src/com/android/settings/search/BaseSearchIndexProvider.java`

The provider supplies three types of data:

**XML resources** -- Preference screen XML files to parse:

```java
@Override
public List<SearchIndexableResource> getXmlResourcesToIndex(Context context, boolean enabled) {
    if (mXmlRes != 0) {
        final SearchIndexableResource sir = new SearchIndexableResource(context);
        sir.xmlResId = mXmlRes;
        return Arrays.asList(sir);
    }
    return null;
}
```

**Raw data** -- Programmatically generated search entries:

```java
@Override
public List<SearchIndexableRaw> getRawDataToIndex(Context context, boolean enabled) {
    final List<SearchIndexableRaw> raws = new ArrayList<>();
    final List<AbstractPreferenceController> controllers = getPreferenceControllers(context);
    for (AbstractPreferenceController controller : controllers) {
        if (controller instanceof BasePreferenceController) {
            ((BasePreferenceController) controller).updateRawDataToIndex(raws);
        }
    }
    return raws;
}
```

**Non-indexable keys** -- Keys to exclude from search results:

```java
@Override
@CallSuper
public List<String> getNonIndexableKeys(Context context) {
    final List<String> nonIndexableKeys = new ArrayList<>();
    if (!isPageSearchEnabled(context)) {
        nonIndexableKeys.addAll(getNonIndexableKeysFromXml(context, true));
        return nonIndexableKeys;
    }
    nonIndexableKeys.addAll(getNonIndexableKeysFromXml(context, false));
    updateNonIndexableKeysFromControllers(context, nonIndexableKeys);
    return nonIndexableKeys;
}
```

The non-indexable key mechanism excludes preferences that are currently
unavailable from search results. An example is a USB debugging option when
developer mode is off.  This is driven by each controller's
`getAvailabilityStatus()`:

```java
// BasePreferenceController.java
public void updateNonIndexableKeys(List<String> keys) {
    final String key = getPreferenceKey();
    if (!keys.contains(key) && !isAvailableForSearch()) {
        keys.add(key);
    }
}
```

### 50.5.4 SettingsSearchIndexablesProvider

The `SettingsSearchIndexablesProvider` is a `ContentProvider` that the
Settings Intelligence app queries to build its search index.

**Source file**: `packages/apps/Settings/src/com/android/settings/search/SettingsSearchIndexablesProvider.java`

It implements the `SearchIndexablesContract` protocol, providing four types
of data through cursor-based queries:

```mermaid
flowchart LR
    SI[Settings Intelligence] -->|queryXmlResources| SSIP[SettingsSearchIndexablesProvider]
    SI -->|queryRawData| SSIP
    SI -->|queryNonIndexableKeys| SSIP
    SI -->|queryDynamicRawData| SSIP
    SI -->|querySiteMapPairs| SSIP
    SI -->|querySliceUriPairs| SSIP
    SSIP -->|iterates| SIR[SearchIndexableResources]
    SIR -->|getSearchIndexProvider| BSP[BaseSearchIndexProvider instances]
    BSP -->|getXmlResourcesToIndex| XML[XML Preference files]
    BSP -->|getRawDataToIndex| RAW[Raw search data]
    BSP -->|getNonIndexableKeys| NIK[Non-indexable keys]
```

The provider also builds a **site map** -- parent-child relationships between
fragments -- so that Settings Intelligence can show breadcrumb paths in
search results:

```java
// SettingsSearchIndexablesProvider.java
@Override
public Cursor querySiteMapPairs() {
    final MatrixCursor cursor = new MatrixCursor(SITE_MAP_COLUMNS);
    final List<DashboardCategory> categories =
            FeatureFactory.getFeatureFactory()
                .getDashboardFeatureProvider().getAllCategories();
    for (DashboardCategory category : categories) {
        final String parentClass = CATEGORY_KEY_TO_PARENT_MAP.get(category.key);
        for (Tile tile : category.getTiles()) {
            String childClass = tile.getMetaData().getString(
                    SettingsActivity.META_DATA_KEY_FRAGMENT_CLASS);
            cursor.newRow()
                    .add(SiteMapColumns.PARENT_CLASS, parentClass)
                    .add(SiteMapColumns.CHILD_CLASS, childClass);
        }
    }
    return cursor;
}
```

### 50.5.5 Injection Indexing

Third-party tiles injected via the dashboard system are also searchable.  The
`getInjectionIndexableRawData()` method iterates all categories and creates
`SearchIndexableRaw` entries for each eligible tile:

```java
// SettingsSearchIndexablesProvider.java
List<SearchIndexableRaw> getInjectionIndexableRawData(Context context) {
    for (DashboardCategory category : dashboardFeatureProvider.getAllCategories()) {
        for (Tile tile : category.getTiles()) {
            if (!isEligibleForIndexing(currentPackageName, tile)) {
                continue;
            }
            final SearchIndexableRaw raw = new SearchIndexableRaw(context);
            raw.title = tile.getTitle(context).toString();
            raw.key = dashboardFeatureProvider.getDashboardKeyForTile(tile);
            raw.summaryOn = tile.getSummary(context).toString();
            raw.className = CATEGORY_KEY_TO_PARENT_MAP.get(tile.getCategory());
            rawList.add(raw);
        }
    }
    return rawList;
}
```

The `isEligibleForIndexing()` method skips Settings' own activity tiles (which
are indexed through their own fragments) and respects the `isSearchable()` flag.

### 50.5.6 Dynamic Raw Data

Some search results need to be generated at query time rather than index time.
The `queryDynamicRawData()` method calls each provider's
`getDynamicRawDataToIndex()`:

```java
// BaseSearchIndexProvider.java
@Override
@CallSuper
public List<SearchIndexableRaw> getDynamicRawDataToIndex(Context context, boolean enabled) {
    final List<SearchIndexableRaw> dynamicRaws = new ArrayList<>();
    if (!isPageSearchEnabled(context)) {
        return dynamicRaws;
    }
    final List<AbstractPreferenceController> controllers = getPreferenceControllers(context);
    for (AbstractPreferenceController controller : controllers) {
        if (controller instanceof BasePreferenceController) {
            ((BasePreferenceController) controller).updateDynamicRawDataToIndex(dynamicRaws);
        }
    }
    return dynamicRaws;
}
```

This is used for preferences whose titles or summaries change dynamically
(e.g., the current Wi-Fi network name).

### 50.5.7 SearchFeatureProvider

The `SearchFeatureProvider` interface connects the Settings app to Settings
Intelligence:

**Source file**: `packages/apps/Settings/src/com/android/settings/search/SearchFeatureProvider.java`

It provides:

- `getSearchIndexableResources()` -- Returns the compile-time-generated registry
- `getSettingsIntelligencePkgName()` -- Returns the package name of the search app
- `initSearchToolbar()` -- Initializes the search bar on the homepage
- `buildSearchIntent()` -- Creates the intent to launch the search UI
- `sendPreIndexIntent()` -- A hook the Settings app calls (for example after
  enabling developer options) to let an OEM build start pre-indexing. The AOSP
  default implementation is an empty no-op

The search toolbar is initialized on the homepage and triggers a transition to
the Settings Intelligence search activity:

```java
// SearchFeatureProvider.java
default void initSearchToolbar(@NonNull FragmentActivity activity, @Nullable View toolbar,
        int pageId) {
    // ...
    final Intent intent = buildSearchIntent(context, pageId)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP);
    toolbar.setOnClickListener(tb -> startSearchActivity(context, activity, pageId, intent));
    toolbar.setHandwritingDelegatorCallback(
            () -> startSearchActivity(context, activity, pageId, intent));
}
```

### 50.5.8 End-to-End Search Flow

```mermaid
sequenceDiagram
    participant User
    participant Homepage as Settings Homepage
    participant SI as Settings Intelligence
    participant SSIP as SettingsSearchIndexablesProvider
    participant BSP as BaseSearchIndexProvider

    User->>Homepage: Tap search bar
    Homepage->>SI: startActivity(searchIntent)
    SI->>SSIP: queryXmlResources()
    SSIP->>BSP: getXmlResourcesToIndex()
    BSP-->>SSIP: List of XML resource IDs
    SI->>SSIP: queryRawData()
    SSIP->>BSP: getRawDataToIndex()
    BSP-->>SSIP: List of SearchIndexableRaw
    SI->>SSIP: queryNonIndexableKeys()
    SSIP->>BSP: getNonIndexableKeys()
    BSP-->>SSIP: List of excluded keys
    SI->>SSIP: querySiteMapPairs()
    SSIP-->>SI: Parent-child fragment map
    SI->>SI: Build search index
    User->>SI: Type query "bluetooth"
    SI->>SI: Search index for matches
    SI-->>User: Display results with breadcrumbs
    User->>SI: Tap result
    SI->>Homepage: Deep-link intent to fragment
```

### 50.5.9 The SettingsIntelligence App

Everything above describes the Settings side of the contract: the annotations,
the providers, and the keys Settings exports. The *consumer* is a separate APK,
`packages/apps/SettingsIntelligence`, package name `com.android.settings.intelligence`.
It owns the search UI, the search index database, and the suggestion backend.
So the Settings app itself ships no search index and no suggestion ranking logic.

The app holds the `READ_SEARCH_INDEXABLES` permission and queries every provider
that answers the `android.content.action.SEARCH_INDEXABLES_PROVIDER` intent, not
just the Settings provider. Any system app can publish a `SearchIndexablesProvider`
and its preferences become searchable from the Settings search bar.

**Search index.** `IndexDatabaseHelper` (in `search/indexing/`) opens an SQLite
database named `search_index.db` whose primary table, `prefs_index`, is an FTS4
virtual table for full-text matching. The `site_map` table is FTS4 as well;
`meta_index` (the index metadata row) and `saved_queries` are plain tables:

**Source file**: `packages/apps/SettingsIntelligence/src/com/android/settings/intelligence/search/indexing/IndexDatabaseHelper.java`

```java
// IndexDatabaseHelper.java
private static final String DATABASE_NAME = "search_index.db";
private static final int DATABASE_VERSION = 121;

interface Tables {
    String TABLE_PREFS_INDEX = "prefs_index";    // FTS4 virtual table
    String TABLE_SITE_MAP = "site_map";          // FTS4: parent/child breadcrumbs
    String TABLE_META_INDEX = "meta_index";      // build fingerprint, locale
    String TABLE_SAVED_QUERIES = "saved_queries";
}
```

`DatabaseIndexingManager` rebuilds the index when the meta row shows a stale build
fingerprint or locale. It calls `PreIndexDataCollector` to walk the registered
providers, converts each row through `IndexDataConverter`, and writes the result
into `prefs_index`. The rebuild is triggered from the search UI rather than by a
broadcast: opening search calls `SearchFeatureProviderImpl.updateIndexAsync()`
(from `SearchFragment`), which hands off to `DatabaseIndexingManager.indexDatabase()`.
That method runs a full re-index only when `IndexDatabaseHelper.isFullIndex()`
reports the stored build fingerprint or locale no longer matches; otherwise it
applies an incremental update.

**Query path.** `SearchActivity` hosts `SearchFragment`, which dispatches each
keystroke to a `SearchResultAggregator`. The aggregator fans the query out to
several `SearchQueryTask` implementations in parallel. `DatabaseResultTask` runs
the FTS4 match against `prefs_index`. `InstalledAppResultTask`,
`InputDeviceResultTask`, and `AccessibilityServiceResultTask` add results that are
not in the static index. Results merge, deduplicate, and rank before display.

`SavedQueryController` records recent queries into the `saved_queries` table so the
empty search screen can show recent searches.

**Suggestions backend.** The same APK exports a `SuggestionService` bound under the
`BIND_SETTINGS_SUGGESTIONS_SERVICE` permission. It extends the framework class
`android.service.settings.suggestions.SuggestionService`, so SystemUI and Settings
homepage suggestion chips call into it:

**Source file**: `packages/apps/SettingsIntelligence/src/com/android/settings/intelligence/suggestions/SuggestionService.java`

```java
public class SuggestionService extends
        android.service.settings.suggestions.SuggestionService {
    @Override
    public List<Suggestion> onGetSuggestions() { /* ... */ }
    @Override
    public void onSuggestionDismissed(Suggestion suggestion) { /* ... */ }
    @Override
    public void onSuggestionLaunched(Suggestion suggestion) { /* ... */ }
}
```

Candidate suggestions come from `SuggestionParser` and are filtered by the
`*EligibilityChecker` classes in `suggestions/eligibility/`. `CandidateSuggestion`
runs them in order inside `initIsEligible()` (provider, connectivity, feature,
account, already-dismissed, automotive) and caches the result; `isEligible()`
simply returns that cached flag. Eligible candidates are then ordered by
`SuggestionRanker`.

The ranker turns each candidate into a feature vector
via `SuggestionFeaturizer` and scores it with a fixed-weight linear function. The
function is a weighted sum (dot product) of features such as whether a suggestion
was shown, dismissed, or clicked and how long ago. The weights are constants in a
`WEIGHTS` map. The score is used directly as the sort key. No sigmoid is applied at runtime. The
source comment notes the weights were fit offline by training a binary classifier.

The features are persisted per-suggestion in `SuggestionEventStore`, and
dismissals and launches feed back through `onSuggestionDismissed` and
`onSuggestionLaunched` so a dismissed suggestion stops resurfacing.

---

## 50.6 Theming and UI

### 50.6.1 Material Design in Settings

The Settings app has evolved through multiple design languages:

- **Holo** (Android 4.x): Dark ActionBar with preference lists
- **Material Design 1** (Android 5.x-8.x): White cards, CollapsingToolbar
- **Material Design 2** (Android 9-11): Rounded corners, accent colors
- **Material Design 3 / Material You** (Android 12+): Dynamic color, large headlines
- **Expressive Design** (Android 16+): New icon styles, enhanced typography

The current theme is selected at runtime:

```java
// SettingsBaseActivity.java
if (isToolbarEnabled() && !isAnySetupWizard) {
    int resId = SettingsThemeHelper.isExpressiveTheme(getApplicationContext())
            ? EXPRESSIVE_LAYOUT_ID : COLLAPSING_LAYOUT_ID;
    super.setContentView(resId);
}
```

For sub-settings pages, the theme is applied based on context:

```java
// SettingsActivity.java
if (isSubSettings(intent) && !WizardManagerHelper.isAnySetupWizard(getIntent())) {
    int themeId = SettingsThemeHelper.isExpressiveTheme(this)
            ? R.style.Theme_SubSettings_Expressive : R.style.Theme_SubSettings;
    setTheme(themeId);
}
```

### 50.6.2 Preference Widgets

The Settings app uses several custom preference widgets beyond the standard
AndroidX `Preference` library:

| Widget | Source | Purpose |
|--------|--------|---------|
| `HomepagePreference` | `widget/HomepagePreference.java` | Homepage tiles with icon, title, summary |
| `SettingsMainSwitchBar` | `widget/SettingsMainSwitchBar.java` | Page-level primary toggle (e.g., Wi-Fi, Developer options) |
| `PrimarySwitchPreference` | `settingslib/` | Preference with an independent switch on the right |
| `SummaryPreference` | `SummaryPreference.java` | Preference with primary/secondary text and chart |
| `RestrictedSwitchPreference` | `RestrictedSwitchPreference` | Switch that shows admin restriction info |
| `LayoutPreference` | `settingslib/` | Wraps a custom layout inside a preference row |
| `SelectorWithWidgetPreference` | `settingslib/` | Radio button preference |
| `CustomListPreference` | `CustomListPreference.java` | List preference with custom dialog |

### 50.6.3 Collapsing Toolbar

Both the homepage and sub-pages use a collapsing toolbar. The toolbar shows a large
title when scrolled to the top. It collapses into the action bar on scroll.

The toolbar implementation lives in `settingslib`:

```
frameworks/base/packages/SettingsLib/CollapsingToolbarBaseActivity/
    src/com/android/settingslib/collapsingtoolbar/
        CollapsingToolbarDelegate.java
        FloatingToolbarHandler.kt
```

The `SettingsBaseActivity` initializes the toolbar delegate in `onCreate()`:

```java
// SettingsBaseActivity.java
mCollapsingToolbarLayout = findViewById(
    com.android.settingslib.collapsingtoolbar.R.id.collapsing_toolbar);
mAppBarLayout = findViewById(R.id.app_bar);
getToolbarDelegate().initCollapsingToolbar(mCollapsingToolbarLayout, mAppBarLayout);
```

### 50.6.4 Two-Pane Layout for Large Screens

On tablets and foldables, Settings uses **Activity Embedding** to show a
two-pane layout. The homepage list is on the left and the selected settings
page is on the right.

The key classes for this are in `packages/apps/Settings/src/com/android/settings/activityembedding/`:

| File | Purpose |
|------|---------|
| `ActivityEmbeddingUtils.java` | Checks if embedding is enabled and screen is large enough |
| `ActivityEmbeddingRulesController.java` | Registers `SplitPairRule` for Settings activities |
| `EmbeddedDeepLinkUtils.kt` | Handles deep links in two-pane mode |

The `SettingsHomepageActivity` detects the two-pane state:

```java
// SettingsHomepageActivity.java
mIsEmbeddingActivityEnabled = ActivityEmbeddingUtils.isEmbeddingActivityEnabled(this);
```

When embedding is active, clicking a homepage tile shows the sub-settings page
in the right pane while keeping the homepage visible on the left.  The
`TopLevelHighlightMixin` highlights the selected tile in the left pane.

#### Two-pane Activity Embedding flow

```mermaid
flowchart TD
    A[SettingsHomepageActivity.onCreate] --> B{Is Embedding Enabled?}
    B -- Yes --> C[Register SplitPairRules]
    C --> D[SplitController manages layout]
    D --> E{Screen wide enough?}
    E -- Yes --> F["Two-pane: Homepage + SubSettings"]
    E -- No --> G[Single-pane: full-screen navigation]
    B -- No --> G
    F --> H[TopLevelHighlightMixin highlights selected tile]
    H --> I[User sees selected tile highlighted on left]
```

In two-pane mode, `SettingsActivity.shouldShowMultiPaneDeepLink()`
detects deep link intents and redirects them through the homepage trampoline.
This makes sure both panes are visible.

### 50.6.5 Homepage Icon Colour Scheme

In the expressive theme, homepage icons use a color scheme system.  Each tile
can declare an icon color scheme in its metadata:

```java
// DashboardFeatureProviderImpl.java
@VisibleForTesting
enum ColorScheme {
    blue_variant(R.color.homepage_blue_variant_fg, R.color.homepage_blue_variant_bg),
    blue(R.color.homepage_blue_fg, R.color.homepage_blue_bg),
    pink(R.color.homepage_pink_fg, R.color.homepage_pink_bg),
    orange(R.color.homepage_orange_fg, R.color.homepage_orange_bg),
    yellow(R.color.homepage_yellow_fg, R.color.homepage_yellow_bg),
    green(R.color.homepage_green_fg, R.color.homepage_green_bg),
    grey(R.color.homepage_grey_fg, R.color.homepage_grey_bg),
    cyan(R.color.homepage_cyan_fg, R.color.homepage_cyan_bg),
    red(R.color.homepage_red_fg, R.color.homepage_red_bg),
    purple(R.color.homepage_purple_fg, R.color.homepage_purple_bg);
}
```

The icon is rendered as an `AdaptiveIcon` with the foreground tinted and
the background filled with the scheme's background color.

### 50.6.6 Setup Wizard Integration

When Settings is launched during the setup wizard, it applies special themes
and transitions:

```java
// SettingsBaseActivity.java
final boolean isAnySetupWizard = WizardManagerHelper.isAnySetupWizard(getIntent());
if (isAnySetupWizard) {
    TransitionHelper.applyForwardTransition(this);
    TransitionHelper.applyBackwardTransition(this);
    if (this instanceof SubSettings) {
        if (SettingsThemeHelper.isExpressiveTheme(this)) {
            setTheme(R.style.SettingsPreferenceTheme_SetupWizard_Expressive);
        } else {
            setTheme(R.style.SettingsPreferenceTheme_SetupWizard);
        }
        ThemeHelper.trySetSuwTheme(this);
    }
}
```

The setup wizard theme removes the toolbar, adds slide transitions, and
uses Google's SetupDesign library for consistent look-and-feel.

### 50.6.7 Edge-to-Edge Display

Modern Android Settings uses edge-to-edge display where the content extends
behind the system bars.  The `Utils.setupEdgeToEdge()` call in
`SettingsBaseActivity` enables this:

- Status bar is transparent
- Navigation bar is transparent
- Content uses `WindowInsetsCompat` for padding

### 50.6.8 Round-Corner Preference Adapter

On the homepage, preferences are rendered with rounded corners using
`RoundCornerPreferenceAdapter`:

```java
// TopLevelSettings.java
@Override
protected RecyclerView.Adapter onCreateAdapter(PreferenceScreen preferenceScreen) {
    if (mIsEmbeddingActivityEnabled && (getActivity() instanceof SettingsHomepageActivity)) {
        return mHighlightMixin.onCreateAdapter(this, preferenceScreen, mScrollNeeded);
    }
    return new RoundCornerPreferenceAdapter(preferenceScreen);
}
```

---

## 50.7 Deep Dive: CategoryManager and Tile Loading

### 50.7.1 CategoryManager as Singleton

The `CategoryManager` is a singleton that caches all dashboard tiles.  It is
the authoritative source for tile data in the Settings app.

**Source file**: `packages/apps/Settings/src/com/android/settings/dashboard/CategoryManager.java`

```java
// CategoryManager.java
public static CategoryManager get(Context context) {
    if (sInstance == null) {
        sInstance = new CategoryManager(context);
    }
    return sInstance;
}
```

Its core data structures:

| Field | Type | Purpose |
|-------|------|---------|
| `mTileByComponentCache` | `Map<Pair<String, String>, Tile>` | Package+Activity to Tile mapping |
| `mCategoryByKeyMap` | `Map<String, DashboardCategory>` | Category key to DashboardCategory |
| `mCategories` | `List<DashboardCategory>` | All categories in order |
| `mInterestingConfigChanges` | `InterestingConfigChanges` | Detects locale/density/theme changes |

### 50.7.2 Category Initialisation Flow

Categories are lazily initialized on first access via `tryInitCategories()`:

```java
// CategoryManager.java
private synchronized void tryInitCategories(Context context, boolean forceClearCache) {
    if (!WizardManagerHelper.isUserSetupComplete(context)) {
        return;  // Don't init during setup wizard
    }
    if (mCategories == null) {
        if (forceClearCache) {
            mTileByComponentCache.clear();
        }
        mCategoryByKeyMap.clear();
        mCategories = TileUtils.getCategories(context, mTileByComponentCache);
        for (DashboardCategory category : mCategories) {
            mCategoryByKeyMap.put(category.key, category);
        }
        backwardCompatCleanupForCategory(mTileByComponentCache, mCategoryByKeyMap);
        mergeSecurityPrivacyKeys(context, mTileByComponentCache, mCategoryByKeyMap);
        sortCategories(context, mCategoryByKeyMap);
        filterDuplicateTiles(mCategoryByKeyMap);
    }
}
```

`TileUtils.getCategories()` queries the `PackageManager` for all activities
with the `com.android.settings.action.EXTRA_SETTINGS` action and groups them
by their declared category.

### 50.7.3 Post-Processing Steps

#### CategoryManager tile post-processing flow

```mermaid
flowchart TD
    A[TileUtils.getCategories] --> B[Build mCategoryByKeyMap]
    B --> C[backwardCompatCleanupForCategory]
    C --> D{Uses old category keys only?}
    D -- Yes --> E[Map to new category keys]
    D -- No --> F[Keep as-is]
    E --> G[mergeSecurityPrivacyKeys]
    F --> G
    G --> H{SafetyCenter enabled?}
    H -- Yes --> I[Merge SECURITY_ADVANCED + PRIVACY into MORE_SECURITY_PRIVACY]
    H -- No --> J[Keep separate]
    I --> K[sortCategories]
    J --> K
    K --> L[Sort tiles by priority then package name]
    L --> M[filterDuplicateTiles]
    M --> N[Remove duplicate ActivityTiles by component]
    N --> O[Remove duplicate ProviderTiles by description]
    O --> P[Categories ready for consumption]
```

**Backward compatibility**: Old category key constants (pre-Android P) are
mapped to current keys using `CategoryKey.KEY_COMPAT_MAP`.

**Security/Privacy merge**: When SafetyCenter is enabled, tiles from
`CATEGORY_SECURITY_ADVANCED_SETTINGS` and `CATEGORY_PRIVACY` are merged into
`CATEGORY_MORE_SECURITY_PRIVACY_SETTINGS`.

**Deduplication**: Tiles pointing to the same component are removed.  For
`ProviderTile` instances, deduplication is based on the tile description.

### 50.7.4 Tile Deny List

The `CategoryMixin` (managed by `SettingsBaseActivity`) maintains a deny list
of components that should be hidden:

```java
// CategoryManager.java
public synchronized void updateCategoryFromDenylist(Set<ComponentName> tileDenylist) {
    for (int i = 0; i < mCategories.size(); i++) {
        DashboardCategory category = mCategories.get(i);
        for (int j = 0; j < category.getTilesCount(); j++) {
            Tile tile = category.getTile(j);
            if (tileDenylist.contains(tile.getIntent().getComponent())) {
                category.removeTile(j--);
            }
        }
    }
}
```

This is used by `SettingsActivity.doUpdateTilesList()` when hardware features
are absent (e.g., no Wi-Fi chip, no battery).

---

## 50.8 Deep Dive: SettingsPreferenceFragment

### 50.8.1 Fragment Base Class

`SettingsPreferenceFragment` is the base class for all settings pages that
display a preference list.

**Source file**: `packages/apps/Settings/src/com/android/settings/SettingsPreferenceFragment.java`

```java
public abstract class SettingsPreferenceFragment extends InstrumentedPreferenceFragment
        implements DialogCreatable, HelpResourceProvider, Indexable {
```

It extends `InstrumentedPreferenceFragment`, which provides metrics/logging
integration, and implements:

- `DialogCreatable` -- Hosts dialog fragments with stable IDs
- `HelpResourceProvider` -- Provides help link URIs for the overflow menu
- `Indexable` -- Enables search indexing

### 50.8.2 Preference Highlighting

When a deep link targets a specific preference (e.g., from search results),
`SettingsPreferenceFragment` highlights it using
`HighlightablePreferenceGroupAdapter`:

The target preference key is passed via `EXTRA_FRAGMENT_ARG_KEY`:

```java
// SettingsActivity.java
public static final String EXTRA_FRAGMENT_ARG_KEY = ":settings:fragment_args_key";
```

The fragment reads this key and scrolls to/highlights the matching preference
when the view is created.

### 50.8.3 Dialog Management

`SettingsPreferenceFragment` provides a stable dialog hosting mechanism.  Each
dialog is identified by an integer ID, and the fragment manages the dialog
lifecycle across configuration changes using `SettingsDialogFragment`.

### 50.8.4 Loading State

For pages that load data asynchronously, `LoadingViewController` shows a
progress indicator until the data is ready.  This prevents the jarring
appearance of an empty screen followed by a sudden list.

### 50.8.5 RestrictedDashboardFragment

`RestrictedDashboardFragment` adds enterprise restriction support:

```java
// DevelopmentSettingsDashboardFragment.java
public DevelopmentSettingsDashboardFragment() {
    super(UserManager.DISALLOW_DEBUGGING_FEATURES);
}
```

When a user restriction is active, the fragment shows an admin-support dialog
or an empty state message instead of the preference list.

---

## 50.9 Deep Dive: The Complete Developer Options Controller List

### 50.9.1 Controller Registration

The `buildPreferenceControllers()` method in
`DevelopmentSettingsDashboardFragment` creates over 100 controller instances.
Here is a representative categorized sample of the controllers registered in
the source. (A handful of niche entries, such as `HdcpCheckingPreferenceController`
and several `DefaultLaunchPreferenceController` instances, are omitted.)

**Source file**: `packages/apps/Settings/src/com/android/settings/development/DevelopmentSettingsDashboardFragment.java` (lines 508-625)

#### Memory and Diagnostics
- `MemoryUsagePreferenceController` -- Shows RAM usage
- `BugReportPreferenceController` -- Take a bug report
- `BugReportHandlerPreferenceController` -- Choose bug report handler app
- `SystemServerHeapDumpPreferenceController` -- Dump system_server heap
- `DevelopmentMemtagPagePreferenceController` -- Memory tagging (MTE)
- `AutomaticSystemServerHeapDumpPreferenceController` -- Auto heap dumps on low memory

#### Security and Boot
- `OemUnlockPreferenceController` -- Enable OEM bootloader unlocking
- `Enable16kPagesPreferenceController` -- Enable 16K page size (experimental)
- `LocalBackupPasswordPreferenceController` -- Desktop backup password

#### Debug Tools
- `AdbPreferenceController` -- USB debugging
- `ClearAdbKeysPreferenceController` -- Revoke USB debug authorizations
- `AdbWirelessDebuggingPreferenceController` -- Wireless debugging (ADB over Wi-Fi)
- `AdbAuthorizationTimeoutPreferenceController` -- ADB auth timeout
- `LocalTerminalPreferenceController` -- Enable local terminal app
- `LinuxTerminalPreferenceController` -- Linux terminal (Crostini-style)
- `BugReportInPowerPreferenceController` -- Bug report in power menu
- `MockLocationAppPreferenceController` -- Mock location provider
- `MockModemPreferenceController` -- Mock modem for telephony testing
- `DebugViewAttributesPreferenceController` -- View attribute inspection
- `SelectDebugAppPreferenceController` -- Select app to debug
- `WaitForDebuggerPreferenceController` -- Wait for debugger attach
- `EnableGpuDebugLayersPreferenceController` -- GPU debug layer support
- `GraphicsDriverEnableAngleAsSystemDriverController` -- Use ANGLE as system GPU driver
- `VerifyAppsOverUsbPreferenceController` -- Verify sideloaded apps
- `ArtVerifierPreferenceController` -- ART bytecode verification

#### Display and Rendering
- `PictureColorModePreferenceController` -- Wide color gamut
- `WebViewAppPreferenceController` -- Choose WebView implementation
- `WebViewDevUiPreferenceController` -- WebView developer tools
- `CoolColorTemperaturePreferenceController` -- Cool color temperature
- `ForcePeakRefreshRatePreferenceController` -- Force highest refresh rate
- `ShowTapsPreferenceController` -- Visual feedback for screen taps
- `PointerLocationPreferenceController` -- Overlay with pointer coordinates
- `ShowKeyPressesPreferenceController` -- Visual feedback for key presses
- `TouchpadVisualizerPreferenceController` -- Touchpad input visualizer
- `ShowSurfaceUpdatesPreferenceController` -- Flash on surface update
- `ShowLayoutBoundsPreferenceController` -- Draw layout bounds
- `ShowHdrSdrRatioPreferenceController` -- Show HDR/SDR brightness ratio
- `ShowRefreshRatePreferenceController` -- Overlay with current refresh rate
- `RtlLayoutPreferenceController` -- Force RTL layout direction
- `EmulateDisplayCutoutPreferenceController` -- Simulated display cutout
- `TransparentNavigationBarPreferenceController` -- Transparent nav bar
- `SecondaryDisplayPreferenceController` -- Simulated secondary display

#### Animation
- `WindowAnimationScalePreferenceController` -- Window animation speed
- `TransitionAnimationScalePreferenceController` -- Activity transition speed
- `AnimatorDurationScalePreferenceController` -- Animator duration multiplier

#### GPU Profiling
- `GpuViewUpdatesPreferenceController` -- Flash views on GPU draw
- `HardwareLayersUpdatesPreferenceController` -- Flash hardware layers
- `DebugGpuOverdrawPreferenceController` -- Color-code overdraw regions
- `DebugNonRectClipOperationsPreferenceController` -- Non-rect clip debugging
- `ForceDarkPreferenceController` -- Force dark mode on all apps
- `ForceMSAAPreferenceController` -- Force 4x MSAA anti-aliasing
- `HardwareOverlaysPreferenceController` -- Disable HW overlays
- `SimulateColorSpacePreferenceController` -- Color blindness simulation
- `ProfileGpuRenderingPreferenceController` -- Profile GPU rendering bars
- `GameDefaultFrameRatePreferenceController` -- Default game frame rate

#### Networking
- `WifiDisplayCertificationPreferenceController` -- Wi-Fi Display certification mode
- `WifiVerboseLoggingPreferenceController` -- Verbose Wi-Fi logging
- `WifiScanThrottlingPreferenceController` -- Wi-Fi scan throttling
- `WifiNonPersistentMacRandomizationPreferenceController` -- Non-persistent MAC
- `MobileDataAlwaysOnPreferenceController` -- Keep mobile data active
- `TetheringHardwareAccelPreferenceController` -- Tethering HW acceleration
- `IngressRateLimitPreferenceController` -- Network ingress rate limiting

#### Bluetooth

Unlike the groups above, the Bluetooth developer controllers are *not* built by
`DevelopmentSettingsDashboardFragment`. Its only Bluetooth entry is a
`DefaultLaunchPreferenceController` for the key `bluetooth_development_settings`,
which launches a dedicated sub-page.  That sub-page's fragment,
`BluetoothDevelopmentSettingsFragment`
(`packages/apps/Settings/src/com/android/settings/development/bluetooth/BluetoothDevelopmentSettingsFragment.kt`),
has its own `buildPreferenceControllers()` that registers the following:

- `BluetoothDeviceNoNamePreferenceController` -- Show nameless devices
- `BluetoothAbsoluteVolumePreferenceController` -- Disable absolute volume
- `BluetoothAvrcpVersionPreferenceController` -- AVRCP version
- `BluetoothMapVersionPreferenceController` -- MAP version
- `BluetoothLeAudioModePreferenceController` -- LE Audio mode
- `BluetoothLeAudioDeviceDetailsPreferenceController` -- LE device info
- `BluetoothLeAudioAllowListPreferenceController` -- LE allowlist
- `BluetoothA2dpHwOffloadPreferenceController` -- Disable A2DP HW offload
- `BluetoothLeAudioHwOffloadPreferenceController` -- Disable LE audio HW offload
- `BluetoothMaxConnectedAudioDevicesPreferenceController` -- Max connected devices
- `BluetoothSnoopLogPreferenceController` -- HCI snoop log
- `BluetoothSnoopLogFilterProfileMapPreferenceController` -- Snoop log MAP filter
- `BluetoothSnoopLogFilterProfilePbapPreferenceController` -- Snoop log PBAP filter
- `BluetoothCodecListPreferenceController` -- Audio codec selection
- `BluetoothSampleRateDialogPreferenceController` -- Audio sample rate
- `BluetoothBitPerSampleDialogPreferenceController` -- Audio bit depth
- `BluetoothQualityDialogPreferenceController` -- Audio quality
- `BluetoothChannelModeDialogPreferenceController` -- Audio channel mode
- `BluetoothHDAudioPreferenceController` -- HD Audio toggle
- `BluetoothStackLogPreferenceController` -- Bluetooth stack log level

#### NFC
- `NfcSnoopLogPreferenceController` -- NFC HCI snoop log
- `NfcVerboseVendorLogPreferenceController` -- Verbose NFC vendor log

#### Audio
- `UsbAudioRoutingPreferenceController` -- Disable USB audio routing

#### Process Management
- `StayAwakePreferenceController` -- Screen stays on while charging
- `StrictModePreferenceController` -- StrictMode flash on violation
- `KeepActivitiesPreferenceController` -- Destroy activities on leave
- `BackgroundProcessLimitPreferenceController` -- Background process limit
- `CachedAppsFreezerPreferenceController` -- Freeze cached apps
- `ShowFirstCrashDialogPreferenceController` -- Show crash dialog on first crash
- `AppsNotRespondingPreferenceController` -- Show ANR dialog for background apps
- `NotificationChannelWarningsPreferenceController` -- Channel warning toasts
- `PhantomProcessPreferenceController` -- Phantom process monitoring

#### Logging
- `LogdSizePreferenceController` -- Logger buffer sizes (64K - 8M)
- `LogPersistPreferenceController` -- Persist logs across reboot
- `EnableVerboseVendorLoggingPreferenceController` -- Vendor verbose logging
- `PrintVerboseLoggingController` -- Print service verbose logging

#### Desktop and Windowing
- `ResizableActivityPreferenceController` -- Force activities resizable
- `FreeformWindowsPreferenceController` -- Freeform window support
- `DesktopModePreferenceController` -- Desktop mode
- `DesktopModeSecondaryDisplayPreferenceController` -- Desktop on secondary display
- `DesktopExperiencePreferenceController` -- Full desktop experience
- `NonResizableMultiWindowPreferenceController` -- Non-resizable in multi-window

#### Miscellaneous
- `AllowAppsOnExternalPreferenceController` -- Apps on external storage
- `ShortcutManagerThrottlingPreferenceController` -- Shortcut rate limiting
- `EnableGnssRawMeasFullTrackingPreferenceController` -- Raw GNSS measurements
- `DefaultUsbConfigurationPreferenceController` -- Default USB mode
- `DisableUserspaceAoaPreferenceController` -- Forces `persist.sys.usb.force_disable_userspace_aoa` (behind `android.hardware.usb.flags.enable_aoa_userspace_implementation`, prompts for reboot)
- `EnableWebAppMinterPreferenceController` -- Exposes the Web App Service toggle, and hides it when `com.android.webapp.flags.enable_web_app_service_by_default` is active
- `OverlaySettingsPreferenceController` -- Overlay settings
- `StylusHandwritingPreferenceController` -- Stylus handwriting
- `ForceEnableNotesRolePreferenceController` -- Force Notes role
- `GrammaticalGenderPreferenceController` -- Grammatical gender override
- `SensitiveContentProtectionPreferenceController` -- Content sensitivity
- `SharedDataPreferenceController` -- Shared storage
- `DisableAutomaticUpdatesPreferenceController` -- Disable OTA updates
- `SelectDSUPreferenceController` -- Dynamic System Updates
- `AutofillCategoryController` -- Autofill settings
- `AutofillLoggingLevelPreferenceController` -- Autofill debug logging
- `AutofillResetOptionsPreferenceController` -- Reset autofill state

### 50.9.2 Enable/Disable Callbacks

When the master switch is toggled, every controller receives a callback:

```java
// DevelopmentSettingsDashboardFragment.java
private void enableDeveloperOptions() {
    DevelopmentSettingsEnabler.setDevelopmentSettingsEnabled(getContext(), true);
    for (AbstractPreferenceController controller : mPreferenceControllers) {
        if (controller instanceof DeveloperOptionsPreferenceController) {
            ((DeveloperOptionsPreferenceController) controller).onDeveloperOptionsEnabled();
        }
    }
}

private void disableDeveloperOptions() {
    DevelopmentSettingsEnabler.setDevelopmentSettingsEnabled(getContext(), false);
    final SystemPropPoker poker = SystemPropPoker.getInstance();
    poker.blockPokes();
    for (AbstractPreferenceController controller : mPreferenceControllers) {
        if (controller instanceof DeveloperOptionsPreferenceController) {
            ((DeveloperOptionsPreferenceController) controller).onDeveloperOptionsDisabled();
        }
    }
    poker.unblockPokes();
    poker.poke();
}
```

The `SystemPropPoker.blockPokes()` / `unblockPokes()` / `poke()` sequence
ensures that system property changes are batched and all services are notified
exactly once.

---

## 50.10 Deep Dive: SettingsProvider Internals

### 50.10.1 SettingsState and XML Persistence

Each namespace (system, secure, global) is backed by a `SettingsState` object
that handles in-memory caching and XML persistence.

**Source file**: `frameworks/base/packages/SettingsProvider/src/com/android/providers/settings/SettingsState.java`

Key characteristics:

- Settings are stored as an `ArrayMap<String, Setting>` for fast key lookup
- Writes are batched and persisted asynchronously via a `Handler` message
- The XML file uses a versioned format with support for default values
- A fallback copy mechanism creates `.fallback` files for crash recovery
  (`FALLBACK_FILE_SUFFIX = ".fallback"`)

### 50.10.2 Setting Keys and Types

Each setting entry internally contains:

| Field | Description |
|-------|-------------|
| `name` | The setting key (e.g., "screen_brightness") |
| `value` | The current value as a string |
| `defaultValue` | The default value (used for reset operations) |
| `packageName` | The package that last wrote this setting |
| `tag` | Optional tag for selective reset |
| `defaultFromSystem` | Whether the setting's default value was set by the system |
| `id` | Auto-incrementing generation ID for change tracking |

### 50.10.3 Generation Tracking

The SettingsProvider uses a generation-tracking mechanism for efficient
change detection.  The counters live in `GenerationRegistry`
(`frameworks/base/packages/SettingsProvider/src/com/android/providers/settings/GenerationRegistry.java`),
which the provider bumps via `incrementGeneration()` on each mutation.
Clients can pass a generation number with their
read request, and the provider returns whether the data has changed:

```java
// In the call() method
return packageValueForCallResult(SETTINGS_TYPE_GLOBAL, name, requestingUserId,
        Context.DEVICE_ID_DEFAULT, setting, isTrackingGeneration(args));
```

The `Settings` framework class uses this on the client side to maintain a
local cache.  If the generation has not changed, the cached value is used
without IPC -- making settings reads extremely fast.

### 50.10.4 Broadcast Notifications

Beyond `ContentObserver`, certain settings changes trigger system-wide
broadcasts.  For example, changing `AIRPLANE_MODE_ON` triggers an
`ACTION_AIRPLANE_MODE_CHANGED` broadcast that all interested apps receive.

### 50.10.5 Permission Model

| Namespace | Read | Write |
|-----------|------|-------|
| `Settings.System` | All apps | `WRITE_SETTINGS` (app-op "special app access", granted via Settings > Modify system settings) |
| `Settings.Secure` | All apps (public keys only) | Signature-level or `WRITE_SECURE_SETTINGS` |
| `Settings.Global` | All apps (public keys only) | Signature-level or `WRITE_SECURE_SETTINGS` |
| `DeviceConfig` | System apps | `WRITE_DEVICE_CONFIG` (signature) |

Starting from Android S, read access to non-public settings is restricted.
The provider maintains `sReadableSecureSettings`, `sReadableSystemSettings`,
and `sReadableGlobalSettings` sets that define which keys are publicly
readable.

### 50.10.6 Setting Limits for Third-Party Apps

To prevent abuse, the provider limits how many custom settings third-party
apps can add to `Settings.System`:

- Apps targeting API 22 (Lollipop MR1) or lower receive a warning when
  adding custom settings

- Apps targeting API 23+ are prohibited from adding custom system settings

When a package is uninstalled, all settings it added are automatically deleted.

---

## 50.11 Deep Dive: The FeatureFactory Extension Point

### 50.11.1 Architecture

The `FeatureFactory` is the primary OEM extension mechanism for the Settings
app.  It is an abstract Kotlin class exposing a provider for each subsystem
(dashboard, search, metrics, security, and so on):

**Source file**: `packages/apps/Settings/src/com/android/settings/overlay/FeatureFactory.kt`

OEMs override it. They subclass the application and return a custom
`FeatureFactory` from `getFeatureFactory()`. No resource string or
reflection is involved (see 50.11.3).

### 50.11.2 Available Providers

| Provider Interface | Default Implementation | OEM Can Customise |
|-------------------|----------------------|-------------------|
| `DashboardFeatureProvider` | `DashboardFeatureProviderImpl` | Tile binding, icon styling |
| `SearchFeatureProvider` | `SearchFeatureProviderImpl` | Search intelligence integration |
| `MetricsFeatureProvider` | `SettingsMetricsFeatureProvider` | Analytics/logging backend |
| `SupportFeatureProvider` | (null) | Help & feedback integration |
| `SecurityFeatureProvider` | `SecurityFeatureProviderImpl` | Security settings customisation |
| `EnterprisePrivacyFeatureProvider` | `EnterprisePrivacyFeatureProviderImpl` | MDM controls |
| `AccountFeatureProvider` | `AccountFeatureProviderImpl` | Account management |

### 50.11.3 How the Factory is Loaded

There is no reflection and no `config_featureFactory` resource. `FeatureFactory`
is an abstract Kotlin class whose companion object holds the singleton and a
`setFactory` setter; `SettingsApplication` installs the concrete factory in
`attachBaseContext`:

```kotlin
// overlay/FeatureFactory.kt
abstract class FeatureFactory {
    // ... abstract / open provider members ...
    companion object {
        private var _factory: FeatureFactory? = null

        @JvmStatic
        val featureFactory: FeatureFactory
            get() = _factory
                ?: throw UnsupportedOperationException("No feature factory configured")

        @JvmStatic
        fun setFactory(appContext: Context, factory: FeatureFactory) {
            _appContext = appContext
            _factory = factory
        }
    }
}
```

```java
// SettingsApplication.java
@Override
protected void attachBaseContext(Context base) {
    super.attachBaseContext(base);
    FeatureFactory.setFactory(this, getFeatureFactory());
}

@NonNull
protected FeatureFactory getFeatureFactory() {
    return new FeatureFactoryImpl();
}
```

To customize Settings, an OEM subclasses `SettingsApplication` and overrides
`getFeatureFactory()` to return its own `FeatureFactoryImpl` subclass. The
chosen instance is what `FeatureFactory.getFeatureFactory()` returns everywhere
else in the app.

---

## 50.12 Deep Dive: Slices Integration

### 50.12.1 Settings Slices

Settings exposes individual preferences as Android **Slices** -- remote
UI snippets that can be embedded in other apps (like the Google app or
Quick Settings).

The `SettingsSliceProvider` (in `packages/apps/Settings/src/com/android/settings/slices/`)
maps preference keys to Slice URIs:

```
content://com.android.settings.slices/action/<preference_key>
```

Each `BasePreferenceController` can declare its slice type:

```java
// BasePreferenceController.java
@Override
public Uri getSliceUri() {
    return new Uri.Builder()
            .scheme(ContentResolver.SCHEME_CONTENT)
            .authority(SettingsSliceProvider.SLICE_AUTHORITY)
            .appendPath(SettingsSlicesContract.PATH_SETTING_ACTION)
            .appendPath(getPreferenceKey())
            .build();
}
```

### 50.12.2 Slice Types

| Type | Behaviour |
|------|-----------|
| `INTENT` | Clicking the slice opens the settings page |
| `SWITCH` | The slice contains an inline toggle switch |
| `SLIDER` | The slice contains an inline slider |

---

## 50.13 Deep Dive: The AndroidManifest

### 50.13.1 Scale and Permissions

The Settings app `AndroidManifest.xml` is one of the largest manifest files in
AOSP.  It declares:

- Over 240 activities (one per settings page)
- Multiple content providers (search, slices, biometrics)
- Services (dump service, settings service)
- Broadcast receivers (boot, locale change, package change)

The app runs with `android.uid.system` shared UID, giving it system-level
access:

```xml
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.android.settings"
    coreApp="true"
    android:sharedUserId="android.uid.system">
```

It declares an extensive set of permissions including:

```xml
<uses-permission android:name="android.permission.WRITE_SETTINGS" />
<uses-permission android:name="android.permission.WRITE_SECURE_SETTINGS" />
<uses-permission android:name="android.permission.DEVICE_POWER" />
<uses-permission android:name="android.permission.CHANGE_CONFIGURATION" />
<uses-permission android:name="android.permission.BLUETOOTH_PRIVILEGED" />
<uses-permission android:name="android.permission.MASTER_CLEAR" />
<uses-permission android:name="android.permission.READ_PRIVILEGED_PHONE_STATE" />
<uses-permission android:name="android.permission.MANAGE_USB" />
<uses-permission android:name="android.permission.MANAGE_USERS" />
```

### 50.13.2 Activity Declaration Pattern

Each settings page activity is declared with metadata that maps it to a
fragment and a highlight menu key:

```xml
<activity
    android:name=".Settings$DevelopmentSettingsActivity"
    android:label="@string/development_settings_title"
    android:exported="true">
    <intent-filter android:priority="1">
        <action android:name="android.settings.APPLICATION_DEVELOPMENT_SETTINGS"/>
        <category android:name="android.intent.category.DEFAULT"/>
    </intent-filter>
    <meta-data
        android:name="com.android.settings.FRAGMENT_CLASS"
        android:value="com.android.settings.development.DevelopmentSettingsDashboardFragment"/>
    <meta-data
        android:name="com.android.settings.HIGHLIGHT_MENU_KEY"
        android:value="@string/menu_key_system"/>
</activity>
```

This pattern means that:

- External apps can launch `android.settings.APPLICATION_DEVELOPMENT_SETTINGS`
- `SettingsActivity` reads the `FRAGMENT_CLASS` metadata to know which
  fragment to display

- The `HIGHLIGHT_MENU_KEY` tells the two-pane layout which homepage tile
  to highlight

### 50.13.3 Tile Injection in Manifest

The Settings app's own top-level rows do *not* come from manifest tile
injection -- they are declared statically in `res/xml/top_level_settings.xml`.
The manifest-based tile mechanism is primarily how *other* apps inject entries.
Settings does use it for one of its own screens. The backup settings
activity marks itself as a dynamic tile with the `IA_SETTINGS` action:

```xml
<activity android:name=".backup.UserBackupSettingsActivity"
    ...>
    <!-- Mark the activity as a dynamic setting -->
    <intent-filter>
        <action android:name="com.android.settings.action.IA_SETTINGS" />
    </intent-filter>
    <!-- Tell Settings app which category it belongs to -->
    <meta-data android:name="com.android.settings.category"
               android:value="com.android.settings.category.ia.system" />
    <meta-data android:name="com.android.settings.icon"
               android:resource="@drawable/ic_settings_backup" />
    <meta-data android:name="com.android.settings.order" android:value="-60"/>
</activity>
```

The `order` metadata controls the position within the category.

---

## 50.14 Deep Dive: Catalyst / Settings Page Architecture (SPA)

### 50.14.1 The Catalyst Migration

AOSP is migrating Settings pages off the traditional `DashboardFragment` + XML
approach onto a declarative architecture called **Catalyst**.  Catalyst is the
successor to the earlier Compose-based SPA (Settings Page Architecture). Both
still ship, but in Android 17 the active migration happens in Catalyst.

The migration is gated by two flags. The first is
`com.android.settings.flags.catalyst` (the master
switch checked in `SettingsApplication.onCreate()`). The second is a rolling
per-quarter flag in `aconfig/catalyst/miscs.aconfig` (`catalyst_migration_26q2`,
`catalyst_migration_26q3`, `catalyst_migration_26q4`, `catalyst_schema_26q4`,
`catalyst_migration_27q1`, and `catalyst_migration_27q2`). Android 17 QPR2 also
removes the retired `catalyst_settings_search` flag. A given screen renders
through Catalyst only when its own feature flag is enabled.

Old screens use an XML `PreferenceScreen` plus a set of
imperative `BasePreferenceController` subclasses. Catalyst instead declares the
screen as a single Kotlin class annotated with `@ProvidePreferenceScreen`. The
class *describes* its preference hierarchy. It also implements small provider
interfaces for the behaviors it needs (availability, summary, indexing,
lifecycle).

New API-only declarations can also extend `PreferencesApiScreen` (in
`frameworks/base/packages/SettingsLib/Metadata/`) to expose typed get/set
contracts for existing fragments without replacing their XML layout. By Android
17 QPR2 over 270 `*Screen.kt` files (312 `@ProvidePreferenceScreen` declarations)
exist across the tree.  The model buys:

- Type-safe preference definitions instead of string-keyed XML
- A single declarative source of truth for UI, search index, and the
  AppFunctions "device state" surface (§50.14.8)
- Programmatic preference composition via a Kotlin DSL
- Per-screen feature-flag gating and incremental, hybrid-mode migration

**Key source files**:

| File | Role |
|------|------|
| `packages/apps/Settings/src/com/android/settings/CatalystSettingsActivity.kt` | Activity + fragment that host a Catalyst screen |
| `frameworks/base/packages/SettingsLib/Metadata/src/com/android/settingslib/metadata/Annotations.kt` | `@ProvidePreferenceScreen` / `@ProvidePreferenceScreenOptions` |
| `frameworks/base/packages/SettingsLib/Metadata/src/com/android/settingslib/metadata/PreferenceScreenRegistry.kt` | Runtime registry of screen factories |
| `frameworks/base/packages/SettingsLib/Metadata/processor/` | Annotation processor that generates the collector |

### 50.14.2 CatalystSettingsActivity

The `CatalystSettingsActivity` is a Kotlin class that extends
`SettingsActivity` with support for binding to a preference screen by key:

```kotlin
// CatalystSettingsActivity.kt
open class CatalystSettingsActivity
@JvmOverloads
constructor(
    private val bindingScreenKey: String,
    private val fragmentClass: Class<out PreferenceFragment> = CatalystFragment::class.java,
) : SettingsActivity() {

    override fun isValidFragment(fragmentName: String?) = fragmentName == fragmentClass.name

    override fun getInitialFragmentName(intent: Intent?): String = fragmentClass.name

    override fun getInitialFragmentArguments(intent: Intent?): Bundle? =
        (super.getInitialFragmentArguments(intent) ?: Bundle()).apply {
            putString(EXTRA_BINDING_SCREEN_KEY, bindingScreenKey)
            putBundle(EXTRA_BINDING_SCREEN_ARGS,
                intent?.getBundleExtra(EXTRA_BINDING_SCREEN_ARGS))
        }
}
```

Several pages have already been migrated to Catalyst:

```java
// Settings.java -- Catalyst activities
public static class FirmwareVersionActivity extends CatalystSettingsActivity {
    public FirmwareVersionActivity() {
        super(FirmwareVersionScreen.KEY);
    }
}

public static class ResetDashboardActivity extends CatalystSettingsActivity {
    public ResetDashboardActivity() {
        super(ResetDashboardScreen.KEY, ResetDashboardFragment.class);
    }
}

public static class VibrationSettingsActivity extends CatalystSettingsActivity {
    public VibrationSettingsActivity() {
        super(VibrationScreen.KEY, VibrationSettings.class);
    }
}
```

### 50.14.3 CatalystFragment

`CatalystFragment` deliberately extends `DashboardFragment` rather than the
plainer `PreferenceFragment` so that injected tiles and preference highlighting
keep working.  It returns `0` from `getPreferenceScreenResId()` (no XML) and
builds the screen programmatically from the screen creator resolved out of the
`PreferenceScreenRegistry`:

```kotlin
// CatalystSettingsActivity.kt
open class CatalystFragment : DashboardFragment() {
    override fun getPreferenceScreenResId() = 0  // No XML resource

    override fun getLogTag(): String = javaClass.simpleName

    override fun getMetricsCategory() =
        context?.let { getPreferenceScreenCreator(it) as? Instrumentable }?.metricsCategory
            ?: METRICS_CATEGORY_UNKNOWN

    override fun onCreatePreferences(savedInstanceState: Bundle?, rootKey: String?) {
        preferenceScreen = createPreferenceScreen()
        refreshDashboardTiles(logTag)
    }
}
```

### 50.14.4 Hybrid Mode

A screen rarely flips to Catalyst all at once.  In **hybrid mode** the preference
hierarchy is still inflated from XML, but the preference *metadata* (titles,
summaries, indexing) comes from the Catalyst `Screen`.  `DashboardFragment` keys
this off `isCatalystEnabled()`. In hybrid mode it drops any legacy controller
whose key the Catalyst hierarchy already owns. This way the two layers do not
both try to drive the same preference:

```java
// DashboardFragment.java
private void removeControllersForHybridMode() {
    Set<String> keys = getPreferenceKeysInHierarchy();
    Iterator<AbstractPreferenceController> iterator = mControllers.iterator();
    while (iterator.hasNext()) {
        AbstractPreferenceController controller = iterator.next();
        String key = controller.getPreferenceKey();
        if (keys.contains(key)) {
            Log.i(TAG, "Remove preference controller for " + key);
            iterator.remove();
        }
    }
}
```

### 50.14.5 The Declarative Screen Model

The defining 17 change is that a screen is now a *data declaration* rather than
an XML file plus a bag of controllers.  A Catalyst screen is a Kotlin class
annotated with `@ProvidePreferenceScreen(KEY)` that mixes in the provider
interfaces it needs.  `DataSaverScreen` is a compact, representative example
(simplified here -- the real class also overrides `purpose` and `tags(context)`,
and gates availability through `isIndexable`):

```kotlin
// datausage/DataSaverScreen.kt
@ProvidePreferenceScreen(DataSaverScreen.KEY)
open class DataSaverScreen(context: Context) :
    PreferenceScreenMixin,
    PreferenceAvailabilityProvider,
    PreferenceSummaryProvider,
    PreferenceIndexableProvider,
    PreferenceLifecycleProvider {

    override val key get() = KEY
    override val title get() = R.string.data_saver_title
    override val icon: Int get() = R.drawable.ic_settings_data_usage

    override fun isAvailable(context: Context) =
        context.resources.getBoolean(R.bool.config_show_data_saver)

    override fun getSummary(context: Context): CharSequence? = when {
        dataSaverStore.getBoolean(DATA_SAVER_KEY) == true ->
            context.getString(R.string.data_saver_on)
        else -> context.getString(R.string.data_saver_off)
    }

    override fun getPreferenceHierarchy(context: Context, coroutineScope: CoroutineScope) =
        preferenceHierarchy(context) { +DataSaverMainSwitchPreference() }

    override fun isFlagEnabled(context: Context) =
        Flags.catalystRestrictBackgroundParentEntry()

    companion object { const val KEY = "restrict_background_parent_entry" }
}
```

Several things are worth calling out:

- **`preferenceHierarchy { }`** is a DSL from `settingslib/metadata`; the unary
  `+` operator adds a child preference to the screen.  Nested groups and child
  screens compose the same way, so the whole page tree is one expression.
- **Provider interfaces are opt-in.**  A screen that needs to react to data
  changes adds `PreferenceLifecycleProvider` and implements `onCreate` /
  `onStart` / `onResume`. It receives a `PreferenceLifecycleContext`. The screen
  can use that context to call `notifyPreferenceChange(key)` and re-render just
  the affected rows.
  `PreferenceAvailabilityProvider`, `PreferenceSummaryProvider`, and
  `PreferenceIndexableProvider` similarly fold what used to be controller methods
  (`isAvailable`, `getSummary`, search indexing) into the screen class.
- **`isFlagEnabled()`** is the per-screen migration gate.  Until the flag flips,
  the legacy XML + controller path renders the page; afterwards Catalyst owns it.

### 50.14.6 From Annotation to Runtime: Processor, Collector, Registry

`@ProvidePreferenceScreen` has `SOURCE` retention, so it never reaches the APK as
metadata.  Instead an annotation processor under
`frameworks/base/packages/SettingsLib/Metadata/processor/` scans every annotated
class at build time. It generates a *collector*. The
`@ProvidePreferenceScreenOptions` annotation on `SettingsApplication`
configures the name of the collector:

```java
// SettingsApplication.java
@ProvidePreferenceScreenOptions(
        codegenCollector = "com.android.settings/PreferenceScreenCollector/get")
public class SettingsApplication extends Application {
```

At process start, `SettingsApplication.onCreate()` only wires Catalyst up when
the master flag is on, handing the generated factory map to the global
`PreferenceScreenRegistry`:

```java
// SettingsApplication.java
if (Flags.catalyst()) {
    FixedArrayMap<String, PreferenceScreenMetadataFactory> factories =
            preferenceScreenFactories(); // returns PreferenceScreenCollector.get()
    PreferenceScreenRegistry.INSTANCE.setUiPreferenceScreenFactories(factories);
    if (com.android.settingslib.catalyst.flags.Flags.settingsCatalystInfraUpdate26q4()) {
        PreferenceScreenRegistry.INSTANCE.setApiPreferenceScreenFactories(
                ApiAdapterUtils.wrapFactories(factories));
    } else {
        PreferenceScreenRegistry.INSTANCE.setApiPreferenceScreenFactories(factories);
    }
    PreferenceScreenRegistry.INSTANCE.setPreferenceUiActionMetricsLogger(
            new SettingsMetricsLogger(this));
    PreferenceBindingFactory.setDefaultFactory(new SettingsPreferenceBindingFactory());
}
```

When `settings_catalyst_infra_update_26q4`
(`frameworks/base/packages/SettingsLib/aconfig/settingslib_catalyst_flag_declarations.aconfig:12`,
enabled in `cp4a`) is true, `ApiAdapterUtils.wrapFactories(factories)`
(`frameworks/base/packages/SettingsLib/Metadata/src/com/android/settingslib/metadata/preferencesapi/adapter/PreferencesApiScreenFactoryAdapter.kt:78-93`)
adapts legacy v1 factories into `PreferencesApiScreenFactoryAdapter` wrappers for
the API registry.

`PreferenceScreenRegistry` (in `settingslib/metadata`) is an `object` singleton
holding `preferenceScreenMetadataFactories: FixedArrayMap<String,
PreferenceScreenMetadataFactory>`, keyed by screen key.  When
`CatalystSettingsActivity` is launched with a `bindingScreenKey`, the fragment
looks the factory up in the registry and builds the `PreferenceScreenMetadata`.
Then it materializes the `preferenceHierarchy` into live `Preference` widgets.

The same registry also answers whether a screen is *parameterized*. The content
of such a screen depends on arguments (a specific SIM, app, or account). The
screen declares `parameterized = true` and exposes a `parameters(...)` flow.
The registry enumerates that flow.

This is the end-to-end Catalyst chain:

#### Catalyst screen pipeline from build-time annotation to rendered page

```mermaid
flowchart TD
    A["@ProvidePreferenceScreen<br/>(*Screen.kt classes)"] --> B["Annotation processor<br/>(SettingsLib/Metadata/processor)"]
    B --> C["Generated PreferenceScreenCollector"]
    C --> D["SettingsApplication.onCreate()<br/>if Flags.catalyst()"]
    D --> E["PreferenceScreenRegistry<br/>(key to factory map)"]
    F["CatalystSettingsActivity<br/>(bindingScreenKey)"] --> G["CatalystFragment"]
    G --> E
    E --> H["PreferenceScreenMetadata<br/>+ preferenceHierarchy DSL"]
    H --> I["Live Preference widgets<br/>+ search index + AppFunctions metadata"]
```

### 50.14.7 Worked Example: The Supervision Dashboard

Android 17 ships a new top-level **Supervision** dashboard
(`Settings > Supervision`), built natively on Catalyst, that consolidates
on-device parental-supervision controls.  The package lives at
`packages/apps/Settings/src/com/android/settings/supervision/` and the landing
page is declared by `SupervisionDashboardScreen.kt`:

```kotlin
// supervision/SupervisionDashboardScreen.kt
@ProvidePreferenceScreen(SupervisionDashboardScreen.KEY)
open class SupervisionDashboardScreen :
    PreferenceAvailabilityProvider,
    PreferenceScreenMixin,
    PreferenceLifecycleProvider,
    OnRoleHoldersChangedListener {
```

The screen pulls together three groups. The first is a primary switch to toggle
supervision on or off. The second is a list of supervision features (web content
filters, app-store filters, and features that the device's supervising app
injects dynamically). The third is an entry point into PIN management
(`supervision/credentialmanagement/SupervisionPinManagementScreen.kt`).  It
talks to the framework through `android.app.supervision.SupervisionManager` and
watches `RoleManager.ROLE_SUPERVISION` so that when the supervising app changes,
`onRoleHoldersChanged()` rebuilds the injected feature list.

A flag gates the whole feature. The activity in `AndroidManifest.xml` carries
`android:featureFlag="android.app.supervision.flags.enable_supervision_settings_screen"`.
The screen branches on `Flags.enableSupervisionSettingsUiUpdates()`
to choose between the older main-switch layout and the newer set-up-PIN flow.

In Android 17 QPR2, **Supervision App Limits** adds per-app time limits and
app blocking under `packages/apps/Settings/src/com/android/settings/supervision/applimits/`.
`SupervisionManageAllAppsScreen.kt` (`SupervisionManageAllAppsActivity`, action
`android.settings.action.MANAGE_SUPERVISION_APP_LIMITS`), `SupervisionAppLimitEditorScreen.kt`,
and the Compose `SupervisionTimePicker.kt` handle per-app rules. These views
are gated by `android.app.supervision.flags.enable_supervision_package_usage_apis`,
and `SupervisionDashboardScreen.kt` also checks
`Flags.enableSupervisionSettingsSessionUpdates()` before showing the entry row.
This screen is a good template for how to build a brand-new dashboard in the
Catalyst era. It has no preference XML and no bespoke controller stack. It has
only a declarative `Screen` class, a thin `CatalystFragment` subclass
(`SupervisionDashboardFragment`), and a `CatalystSettingsActivity` in the
manifest.

### 50.14.8 API-First: Exposing Settings to On-Device Agents

The declarative metadata does more than draw pixels. It is the source of
truth for an **API-First / AppFunctions** surface that lets on-device agents
read and drive Settings.  The plumbing lives under
`packages/apps/Settings/src/com/android/settings/appfunctions/`. There,
`AbstractDeviceStateAppFunctionService.kt` (subclassed by
`DeviceStateAppFunctionService.kt`) routes incoming requests through typed
aggregators and executors.

In Android 17 QPR2, `DeviceStateAppFunctionType.kt` defines the direct Catalyst
V2 item and screen functions alongside the legacy category getters:

- `getDeviceStateItem` (`GET_DEVICE_STATE`) and `getDeviceStateItems`
  (`GET_DEVICE_STATE_ITEMS`) route through `DeviceStateItemProviderAggregator` to
  `CatalystStateGetterV2Executor.kt`.
- `getDeviceStateScreens` (`GET_DEVICE_STATE_SCREENS`) routes through
  `DeviceStateScreenProviderAggregator` to `CatalystStateGetterV2Executor.kt`.
  Both `GET_DEVICE_STATE_ITEMS` and `GET_DEVICE_STATE_SCREENS` are gated by
  `Flags.catalystMigration26q3()`.
- `setDeviceStateItem` (`SET_DEVICE_STATE`) routes through
  `DeviceStateSetterAggregator` to `CatalystStateSetterV2Executor.kt` and
  `LocalCatalystV2Provider`.
- Every coroutine dispatch installs `SettingsApiCallerSourceContext` with
  `SettingsEnums.SETTINGS_API_CALLER_SOURCE_APP_FUNCTION`. Each V2 executor also
  wires `SettingsApiProviderMetricsLoggerImpl` to log StatsD operation metrics.

A screen opts a preference out by tagging `APP_FUNCTION_NONE` or leaving it
non-writable. High-sensitivity preferences are reported with `writable = false`,
so agents are told up front they cannot change them.  The registry carries
`defaultReadPermit` / `defaultWritePermit` (`ReadWritePermit`) to set the
baseline policy. Read is allowed by default, while write is disallowed by
default. The per-preference declarations then refine this policy. Chapter 51
picks up the AppFunctions and on-device-agent story in depth.

### 50.14.9 Automated Catalyst API-Contract Registry

To keep agent-facing API surfaces from drifting silently, Android 17 QPR2 adds
an automated contract-validation pipeline across
`packages/apps/Settings/settings-api-registry/` and
`packages/apps/Settings/src/com/android/settings/validation/`.

The `settings-api-registry/` directory tracks migration rollout status across
three golden JSON lists:

| File | Tracked Scope | Purpose |
|------|---------------|---------|
| `golden_list_screens.json` | 303 screens | Confirms migrated read-only screen entries |
| `golden_list_preferences.json` | 348 preferences | Lists preferences with completed initial migration |
| `golden_list_preferences_validated.json` | 179 preferences | Subset with verified read/write permission enforcement |

Complementing those lists, `src/com/android/settings/validation/` defines the
typed schema in `ApiContractModels.kt` and `schema.md` (`ApiContractFile`,
`ApiScreenContract`, `ApiPreferenceContract`, `ApiAccessContract`, and
`ApiParamContract`). The committed contract file `settings_api.json` records
184 `PreferencesApiScreen` screens and 222 preferences. Each entry captures its
value type validator, `introducedVersion`, required permissions, preconditions,
and sensitivity level (`NoSensitivity`, `DoNotExpose`, `RequiresConfirmation`,
`DeepLinkOnly`, `MustProvideUndo`, or `Unknown`).

Presubmit enforcement runs through the Robolectric test `SettingsApiGeneratorTest`
(`tests/robotests/src/com/android/settings/validation/SettingsApiGeneratorTest.kt`).
It instantiates every `PreferencesApiScreen` from `PreferenceScreenCollector.get()`,
serializes the live `ApiContractFile` JSON, and fails the build if the output
diverges from `settings_api.json`. Developers regenerate the contract with
`packages/apps/Settings/generate_settings_api_json.sh`, which runs `atest` on
`SettingsApiGeneratorTest` and extracts the JSON payload between
`START_JSON_PAYLOAD` and `END_JSON_PAYLOAD`. Changes to `settings_api.json`
require explicit maintainer approval via `packages/apps/Settings/OWNERS`.

#### Catalyst API-contract validation pipeline

```mermaid
flowchart TD
    A["PreferencesApiScreen subclasses<br/>(@ProvidePreferenceScreen)"] --> B["PreferenceScreenCollector.get()"]
    B --> C["SettingsApiGeneratorTest<br/>(Robolectric presubmit)"]
    C -->|"Compare serialized JSON"| D["src/com/android/settings/validation/settings_api.json"]
    C -->|"Mismatch fails CL"| E["generate_settings_api_json.sh<br/>(atest + payload extraction)"]
    E --> D
    D --> F["packages/apps/Settings/OWNERS<br/>(per-file review gate)"]
```

---

## 50.15 Deep Dive: Testing the Settings App

### 50.15.1 Test Infrastructure

The Settings app has a comprehensive test suite under
`packages/apps/Settings/tests/`:

- **Robolectric tests**: Fast unit tests that run on the host JVM
- **Instrumentation tests**: On-device tests using AndroidX Test
- **Screenshot tests**: Visual regression tests for preference layouts

### 50.15.2 Testing Preference Controllers

Each `BasePreferenceController` is designed to be independently testable:

```java
// Example test structure
@RunWith(RobolectricTestRunner.class)
public class WifiCallingPreferenceControllerTest {
    private Context mContext;
    private WifiCallingPreferenceController mController;

    @Before
    public void setUp() {
        mContext = RuntimeEnvironment.application;
        mController = new WifiCallingPreferenceController(mContext, "test_key");
    }

    @Test
    public void getAvailabilityStatus_wifiCallingSupported_returnsAvailable() {
        // Configure shadow PackageManager to report FEATURE_WIFI
        assertThat(mController.getAvailabilityStatus())
                .isEqualTo(BasePreferenceController.AVAILABLE);
    }
}
```

### 50.15.3 Testing DashboardFragment

The `DashboardFragment` provides the `use()` method that makes it easy to
retrieve and test controllers:

```java
// In a fragment test
DevelopmentSettingsDashboardFragment fragment = new DevelopmentSettingsDashboardFragment();
AdbPreferenceController controller = fragment.use(AdbPreferenceController.class);
assertThat(controller).isNotNull();
```

### 50.15.4 Testing Search Indexing

The search system can be validated by checking that:

1. All indexable fragments declare `SEARCH_INDEX_DATA_PROVIDER`
2. Non-indexable keys match unavailable controllers
3. XML resources are parseable without errors

```bash
# Verify search indexing via adb
adb shell content query \
    --uri content://com.android.settings/settings/indexables_xml_res \
    --projection xmlResId,className
```

---

## 50.16 Performance Considerations

### 50.16.1 Lazy Controller Initialisation

Preference controllers are instantiated via reflection during `onAttach()`,
which can be expensive for pages with many controllers (Developer Options
has 100+).  The Settings app mitigates this by:

1. Using `AsyncTask` for tile list updates
2. Implementing `UiBlocker` for controllers that need async data
3. Using `CountDownLatch` with a 50ms timeout for dynamic tile observers

```java
// DashboardFragment.java
private static final long TIMEOUT_MILLIS = 50L;

private void awaitObserverLatch(CountDownLatch latch) {
    try {
        latch.await(TIMEOUT_MILLIS, TimeUnit.MILLISECONDS);
    } catch (InterruptedException e) {
        // Do nothing
    }
}
```

### 50.16.2 UI Blocker Pattern

Some preferences need to wait for asynchronous data before they can determine
their visibility.  The `UiBlocker` interface marks these controllers:

```java
// BasePreferenceController.java
public interface UiBlocker {
}
```

The `UiBlockerController` in `DashboardFragment` hides all preferences until
every `UiBlocker` controller has reported completion.  This prevents jarky
layout changes as preferences appear one by one.

### 50.16.3 Settings Provider Caching

The `Settings` framework class maintains a per-process LRU cache of settings
values.  Combined with generation tracking, most `Settings.System.getInt()`
calls complete without any IPC.

### 50.16.4 Preference Comparison Callback

`DashboardFragment` sets a `SimplePreferenceComparisonCallback` on the
`PreferenceManager` to enable efficient RecyclerView animations when the
preference list changes:

```java
// DashboardFragment.java
@Override
public void onCreate(Bundle icicle) {
    super.onCreate(icicle);
    getPreferenceManager().setPreferenceComparisonCallback(
            new PreferenceManager.SimplePreferenceComparisonCallback());
}
```

---

## 50.17 Deep Dive: Activity Embedding for Two-Pane Layout

### 50.17.1 Architecture Overview

On large-screen devices (tablets, foldables, ChromeOS), Settings displays a
split layout: the homepage list on the left and the selected sub-page on the
right.  This is implemented using **Activity Embedding** from the Jetpack
WindowManager library.

**Source files**:

- `packages/apps/Settings/src/com/android/settings/activityembedding/ActivityEmbeddingUtils.java`
- `packages/apps/Settings/src/com/android/settings/activityembedding/ActivityEmbeddingRulesController.java`

### 50.17.2 Embedding Detection

`ActivityEmbeddingUtils.isEmbeddingActivityEnabled()` checks whether the
device and configuration support two-pane embedding:

- The screen must be wide enough (based on the smallest width)
- The feature flag must be enabled
- The device must not be in setup wizard

This is checked at multiple points: homepage creation, fragment transitions,
and deep link handling.

### 50.17.3 Split Pair Rules

`ActivityEmbeddingRulesController` registers `SplitPairRule` objects that
define how activities are paired in the split layout:

```mermaid
flowchart LR
    A[SettingsHomepageActivity] --> B[SplitPairRule]
    B --> C[Primary: SettingsHomepageActivity]
    B --> D[Secondary: SubSettings / SettingsActivity stubs]
    C --> E[Left pane: TopLevelSettings]
    D --> F[Right pane: Sub-page fragment]
```

Key rules:

- Homepage is always the primary (left) activity
- Any `SubSettings` or `Settings.*Activity` stub becomes the secondary (right)
- `clearTop` is set so navigating to a new sub-page replaces the right pane
- `finishSecondaryWithPrimary=true` so closing the homepage closes everything

### 50.17.4 Deep Link Handling in Two-Pane Mode

When Settings receives a deep link intent (e.g., from a notification or
another app), `SettingsActivity.shouldShowMultiPaneDeepLink()` determines
whether to show it in two-pane mode:

```java
// SettingsActivity.java
private boolean shouldShowMultiPaneDeepLink(Intent intent) {
    if (!ActivityEmbeddingUtils.isEmbeddingActivityEnabled(this)) {
        return false;
    }
    if (!isTaskRoot() && (intent.getFlags() & Intent.FLAG_ACTIVITY_NEW_TASK) == 0) {
        return false;
    }
    if (intent.getAction() == null) {
        return false;  // Not a deep link
    }
    if (isSubSettings(intent)) {
        return false;
    }
    return true;
}
```

If two-pane deep link is needed, `EmbeddedDeepLinkUtils.tryStartMultiPaneDeepLink()`
trampolines through the homepage activity to ensure both panes are visible.

### 50.17.5 Highlight Mixin

The `TopLevelHighlightMixin` manages visual highlighting of the selected
tile in the left pane.  When a sub-page is shown in the right pane, the
corresponding homepage tile gets a highlight background:

```java
// TopLevelSettings.java
@Override
public boolean onPreferenceTreeClick(Preference preference) {
    if (isDuplicateClick(preference)) {
        return true;  // Prevent re-launching the same page
    }
    ActivityEmbeddingRulesController.registerSubSettingsPairRule(
            getContext(), true /* clearTop */);
    setHighlightPreferenceKey(preference.getKey());
    return super.onPreferenceTreeClick(preference);
}
```

The highlight adapts to configuration changes (e.g., rotation) and
transitions between one-pane and two-pane modes.

### 50.17.6 SplitInfo Callback

The homepage activity listens for split layout changes via
`SplitControllerCallbackAdapter`:

```java
// SettingsHomepageActivity.java
private SplitControllerCallbackAdapter mSplitControllerAdapter;
private SplitInfoCallback mCallback;
```

When the split state changes (e.g., the device folds/unfolds), the callback
updates the homepage layout, icon visibility, and highlight state.

---

## 50.18 Common Debugging Techniques

### 50.18.1 Inspecting Settings Values

```bash
# Read a specific setting
adb shell settings get system screen_brightness
adb shell settings get secure enabled_accessibility_services
adb shell settings get global development_settings_enabled

# Write a setting
adb shell settings put global development_settings_enabled 1

# List all settings in a namespace
adb shell settings list system
adb shell settings list secure
adb shell settings list global

# Delete a setting
adb shell settings delete system custom_setting_key
```

### 50.18.2 Launching Specific Settings Pages

```bash
# Launch by action
adb shell am start -a android.settings.SETTINGS
adb shell am start -a android.settings.WIFI_SETTINGS
adb shell am start -a android.settings.BLUETOOTH_SETTINGS
adb shell am start -a android.settings.APPLICATION_DEVELOPMENT_SETTINGS
adb shell am start -a android.settings.DISPLAY_SETTINGS

# Launch by component
adb shell am start -n com.android.settings/.Settings\$DevelopmentSettingsActivity
adb shell am start -n com.android.settings/.Settings\$WifiSettingsActivity

# Launch a specific fragment
adb shell am start -n com.android.settings/.SubSettings \
    --es ":settings:show_fragment" \
    "com.android.settings.development.DevelopmentSettingsDashboardFragment"
```

### 50.18.3 Debugging Tile Injection

To see which tiles are loaded and their categories:

```bash
# Dump the Settings app state
adb shell dumpsys activity providers com.android.settings

# Check which activities have the settings action
adb shell pm query-activities -a com.android.settings.action.EXTRA_SETTINGS
```

### 50.18.4 Debugging Search Indexing

```bash
# There is no re-index broadcast receiver in AOSP. Re-indexing is driven from the
# search UI: SearchFragment calls updateIndexAsync(), which re-indexes when the
# stored build fingerprint or locale is stale. To force a rebuild, clear the index
# database so the next search opens with an empty/stale fingerprint, then launch
# Settings search.
adb shell pm clear com.android.settings.intelligence
adb shell am start -a com.android.settings.action.SETTINGS_SEARCH

# Query the search-indexables provider directly (requires the
# READ_SEARCH_INDEXABLES permission, so run as root)
adb shell content query \
    --uri content://com.android.settings/settings/indexables_xml_res
```

### 50.18.5 Monitoring Settings Changes

The `settings` shell tool supports only `get`, `put`, `delete`, `list`, and
`reset` -- there is no real-time monitor verb.  To observe changes, either
register a `ContentObserver` from a test app, or diff snapshots of the
provider state:

```bash
# Snapshot the full SettingsProvider state, change something, diff again
adb shell dumpsys settings > before.txt
# ... make a change in the Settings UI ...
adb shell dumpsys settings > after.txt
diff before.txt after.txt
```

### 50.18.6 SettingsProvider Dump

```bash
# Dump complete SettingsProvider state
adb shell dumpsys settings

# This shows:
# - All global, secure, and system settings for each user
# - Generation numbers
# - Default values
# - Package ownership
```

---

## 50.19 Deep Dive: The Setup Wizard Library Stack

Section 50.6.6 showed Settings noticing that it had been launched inside the
setup flow and re-theming itself accordingly. That check is the visible end of
a contract, and the contract has a library behind it. During out-of-box setup
the device does not run one app that does everything. It runs a
*script* of activities — choose a language, join a network, restore a backup,
sign in, set a screen lock. Many of those steps live in ordinary system
apps such as Settings. Something has to make a dozen separately-owned screens
look like one product and agree on what "next" means.

That something is a small stack of libraries in the tree. This section covers
what they provide. There are three of them and the names are confusingly
similar, so it also shows which one a given app actually links against.

### 50.19.1 Three Libraries, One Lineage

The setup-wizard app itself (the thing that owns the script and the branding)
is not in AOSP. What *is* in AOSP is the contract it publishes and the widget
toolkit its steps are expected to use:

| Path | Java package | Role |
|---|---|---|
| `external/setupcompat` | `com.google.android.setupcompat` | The contract and chrome: wizard-manager intent protocol, footer button bar, system-bar handling, partner configuration |
| `external/setupdesign` | `com.google.android.setupdesign` | The look: the Glif layout family, the declarative item hierarchy, dividers and illustrations |
| `frameworks/opt/setupwizard` | `com.android.setupwizardlib` | The original AOSP library, superseded by the two above |

The third entry is the one to be careful about, because its name is the most
obvious and it is the least used. `frameworks/opt/setupwizard` is the older
library; the modern stack lives under `external/` and carries a
`com.google.android` package name. The Settings app links against the modern
pair — its sources import `com.google.android.setupcompat.util.WizardManagerHelper`,
`com.google.android.setupcompat.template.FooterBarMixin` and
`com.google.android.setupdesign.DividerItemDecoration`, not the
`com.android.setupwizardlib` equivalents.

In the current tree the legacy
library retains only two in-tree consumers.
One is `frameworks/base/packages/SimAppDialog`. The other is the automotive
library `frameworks/opt/car/setupwizard`. Its own header describes
`CarWizardManagerHelper` as "Derived from
`com.android.setupwizardlib/WizardManagerHelper.java`"
(`frameworks/opt/car/setupwizard/library/main/src/com/android/car/setupwizardlib/util/CarWizardManagerHelper.java:23`).
Chapter 62 covers the automotive setup flow that library serves.

The three share a design, so reading the old one is not wasted effort. The
template-and-mixin mechanism below appears in both. `GlifLayout`,
`GlifListLayout`, `GlifPatternDrawable` and the `items/` hierarchy exist under
both package names. When you follow a stack trace, the package prefix is what
tells you which generation you are in.

### 50.19.2 The Wizard-Manager Intent Contract

The flow is a chain of activities, and `WizardManagerHelper`
(`external/setupcompat/main/java/com/google/android/setupcompat/util/WizardManagerHelper.java`)
is the whole of the protocol that chains them. A step does not know what comes
after it. It finishes by asking for the next intent and starting it:

```java
public static final String ACTION_NEXT = "com.android.wizard.NEXT";   // :54

public static Intent getNextIntent(Intent originalIntent, int resultCode) {  // :112
```

`getNextIntent` builds an `ACTION_NEXT` intent that carries the original's
wizard-manager extras plus the result code. The setup wizard listens for that
action. It consults its script and launches whatever step comes next. The
step's only influence over the route is the result code. `ResultCodes`
(`external/setupcompat/main/java/com/google/android/setupcompat/util/ResultCodes.java:24`)
gives it a small vocabulary beyond the usual OK and CANCELED: `RESULT_SKIP`,
`RESULT_RETRY`, `RESULT_ACTIVITY_NOT_FOUND`, `RESULT_LIFECYCLE_NOT_MATCHED`,
`RESULT_FLOW_NOT_MATCHED`.

The extras that ride along tell a step what kind of run it is in.
They are `EXTRA_WIZARD_BUNDLE` (:56), `EXTRA_IS_FIRST_RUN` (:62), `EXTRA_IS_DEFERRED_SETUP`
(:65), `EXTRA_IS_PRE_DEFERRED_SETUP` (:68), `EXTRA_IS_PORTAL_SETUP` (:71),
`EXTRA_THEME` (:96) and `EXTRA_USE_IMMERSIVE_MODE` (:97). An activity that
launches another activity within the flow should forward them with
`copyWizardManagerExtras` (:146). If they are dropped, the next screen loses its
theme and its sense of where it is.

Two of the helper's predicates answer a question that reaches well beyond
setup, and they are backed by the settings keys Section 50.4 tabulates:

```java
public static boolean isUserSetupComplete(Context context)   // :188
public static boolean isDeviceProvisioned(Context context)   // :203
```

These read `Settings.Secure.user_setup_complete` and
`Settings.Global.device_provisioned` (:99-100). The rest of the platform keys
a large amount of behavior off those two flags. This is why Section 50.6.6
guards initialization with `isUserSetupComplete`. A system app that starts its
normal job in the middle of out-of-box setup is a bug, not a feature.

Settings actually calls `isAnySetupWizard` (:264) to decide on its theme. This
predicate is broader than `isSetupWizardIntent` (:175). It is true for the
deferred and pre-deferred variants as well as the first-run flow. So a screen
reached from "finish setting up your device" weeks later still dresses
correctly.

### 50.19.3 Templates and Mixins

The layout side solves a different problem. Different teams write the steps.
The steps must share a header, an icon, a progress indicator and a footer
button bar. They must do this without sharing a base activity class. The
libraries solve it with composition rather than inheritance.

`TemplateLayout`
(`external/setupcompat/main/java/com/google/android/setupcompat/internal/TemplateLayout.java:45`)
is a `FrameLayout` that inflates a template resource, locates a container
inside it, and then redirects children into that container:

```java
@Override
public void addView(View child, int index, ViewGroup.LayoutParams params) {  // :131
  container.addView(child, index, params);
}
```

So an activity writes its own content as if it were the whole screen, and the
template wraps it in the shared chrome. **Mixins** supply the chrome's
behavior. They are registered by class marker and retrieved the same way:

```java
protected <M extends Mixin> void registerMixin(Class<M> cls, M mixin)   // :98
public <M extends Mixin> M getMixin(Class<M> cls)                       // :126
```

`Mixin` itself is a marker interface with no methods. The map uses a `Class`
marker as the key, rather than the concrete type, so that substitution works.
A template can register a subclass under the base marker. Callers that ask for
the base get the specialized behavior. They do not know that it exists.

The layout hierarchy an app sees is
`GlifLayout` → `PartnerCustomizationLayout` → `TemplateLayout`
(`external/setupdesign/main/src/com/google/android/setupdesign/GlifLayout.java:111`,
`external/setupcompat/main/java/com/google/android/setupcompat/PartnerCustomizationLayout.java:62`),
which is also the division of labor: design, OEM customization, mechanism.
`GlifLayout`'s constructor registers the set a setup screen can expect
(`GlifLayout.java:174-188`) — `HeaderMixin`, `DescriptionMixin`, `IconMixin`,
`ProfileMixin`, `ProgressBarMixin`, `IllustrationProgressMixin` and
`RequireScrollMixin`, among others.

Two mixins need a closer look. `FooterBarMixin`
(`external/setupcompat/main/java/com/google/android/setupcompat/template/FooterBarMixin.java:83`)
owns the primary and secondary buttons at the bottom of every setup screen
(`setPrimaryButton` at :559, `setSecondaryButton` at :667). This is why "Next"
and "Skip" sit in the same place on screens that different apps own. They also
have the same style on every screen.

`RequireScrollMixin`
(`external/setupdesign/main/src/com/google/android/setupdesign/template/RequireScrollMixin.java:47`)
is the more interesting one, because it encodes a requirement rather than a
style. Its own documentation says that it requires "a scrollable container
... to be scrolled to bottom, making sure that the user sees all content above
and below the fold". `requireScrollWithButton` (:191) implements that. It turns
the footer's primary button into a "More" affordance until the user scrolls
through the content.

Consent and legal screens are the reason this exists. It
is the difference between a user who was shown terms and a user who had the
opportunity to read them.

### 50.19.4 Partner Configuration

OEMs need setup to carry their branding. A fork of the libraries for each
device would be unmaintainable. `PartnerConfigHelper`
(`external/setupcompat/partnerconfig/java/com/google/android/setupcompat/partnerconfig/PartnerConfigHelper.java:54`)
inverts the dependency instead: the setup wizard on the device exposes a
content provider, and the library queries it.

```java
public static final String SUW_AUTHORITY = "com.google.android.setupwizard.partner";  // :58
static final String SUW_GET_PARTNER_CONFIG_METHOD = "getOverlayConfig";               // :60
```

The helper calls that method through `ContentResolver.call` and caches the
returned bundle. The `PartnerConfig` enum names the individual knobs:
`CONFIG_STATUS_BAR_BACKGROUND`, `CONFIG_LIGHT_STATUS_BAR`,
`CONFIG_NAVIGATION_BAR_BG_COLOR`, `CONFIG_FOOTER_BAR_BG_COLOR`,
`CONFIG_FOOTER_BAR_MIN_HEIGHT` and so on. So a partner adjusts the chrome by
publishing values, not by patching layouts. `PartnerCustomizationLayout` sits
between `GlifLayout` and `TemplateLayout`. That is where those values are
applied.

### 50.19.5 What This Means for Settings

The two halves together explain the code in Section 50.6.6. When Settings runs
as a setup step, it is a guest in someone else's flow. It must look like the
surrounding screens (hence `ThemeHelper.trySetSuwTheme` and the `SetupWizard`
theme variants). It must not show its own toolbar or navigation affordances
(hence the `isAnySetupWizard` guards around toolbar setup and Up navigation).
It must hand control back through `getNextIntent`. It must not simply finish.

It also explains a constraint that catches people who add features to
Settings. Any code that runs at startup has to ask whether setup has completed
before it does anything user-visible. The `isUserSetupComplete` check quoted in
Section 50.6.6 is not defensive programming. It is the flow contract. During
setup, the user should see only the screen that the wizard put there.

In `cp4a`, `enable_setuplib_in_a11y_setup_page`
(`packages/apps/Settings/aconfig/accessibility/accessibility_flags.aconfig:89`)
migrates Accessibility Setup Wizard flows to SetupLib templates.
`AndroidManifest.xml:2832-2914` switches `ACTION_ACCESSIBILITY_SETTINGS_FOR_SUW`
from `AccessibilitySettingsForSetupWizardActivity` and its `<activity-alias>`
entries to `AccessibilitySetupWizardActivity`
(`src/com/android/settings/accessibility/setupwizard/AccessibilitySetupWizardActivity.kt:33-77`)
and `TextReadingSetupWizardActivity`. These activities host
`BaseSetupWizardFragment` (`BaseSetupWizardFragment.kt:33-65`) on a
`GlifRecyclerLayout` styled with `ThemeHelper`.
`AccessibilityEditShortcutsActivity.kt:42` also branches on
`Flags.enableSetuplibInA11ySetupPage() && !isUserSetupCompleted(this)`.

---

## 50.20 Desktop Settings Reorganization

Android 17 QPR2 reorganizes the Settings homepage and device categories for
large-screen desktop targets. The rollout is coordinated through
`packages/apps/Settings/src/com/android/settings/utils/DesktopSettingsUtils.kt`
and the flag definitions in
`packages/apps/Settings/aconfig/settings_desktop_flag_declarations.aconfig`.

### 50.20.1 Desktop Homepage, Top-Level Bluetooth, and Device Categories

Three helper predicates in `DesktopSettingsUtils.kt` govern the desktop layout:

- **`shouldShowTopLevelDeviceCategory(context)`**: Checks
  `Flags.showTopLevelDeviceCategory()` and
  `R.bool.config_show_top_level_device_category`. When true, `TopLevelSettings`
  loads `res/xml/top_level_settings_expressive_desktop.xml`, which surfaces a
  dedicated **Device & accessories** homepage entry backed by
  `DeviceDashboardFragment`.
- **`shouldShowDesktopSettingsReorg(context)`**: Checks
  `Flags.desktopSettingsReorg()` (`com.android.settings.flags.desktop_settings_reorg`)
  alongside `R.bool.config_show_desktop_settings_reorg` to separate wireless
  connections from physical peripherals.
- **`isDesktopSettingsReorgEnabled()`**: Checks `Flags.desktopSettingsReorg()`
  together with the system property
  `settings.bluetooth.top_level_bluetooth.enabled`.

When `isDesktopSettingsReorgEnabled()` is true, Bluetooth moves out of
**Connected devices** onto its own top-level homepage row (`top_level_bluetooth`),
hosted by `TopLevelBluetoothDashboardFragment` and
`res/xml/top_level_bluetooth_screen.xml`. `Settings.BluetoothDashboardActivity`
(`Settings.java:107-116`) defaults to `BluetoothDashboardFragment`
(`AndroidManifest.xml:6261-6262`), and returns `TopLevelBluetoothDashboardFragment`
when `isDesktopSettingsReorgEnabled()` is true. Meanwhile,
`SettingsActivity.doUpdateTilesList()` (`SettingsActivity.java:843-860`) toggles
`Settings.BluetoothSettingsActivity` (`ConnectedDeviceDashboardFragment`) against
`Settings.BluetoothSettingsDesktopActivity` (`TopLevelBluetoothDashboardFragment`).
Printing can also move into **Device &
accessories** when `shouldMovePrintSettingsToDeviceAccessories(context)`
(`Flags.movePrintSettingsToDeviceAccessories()`) is enabled.

### 50.20.2 Password-by-Default LSKF for Desktop

On phones and tablets, Setup Wizard defaults the lock screen knowledge factor
(LSKF) prompt to a numeric PIN. In Android 17 QPR2, `BiometricUtils`
(`packages/apps/Settings/src/com/android/settings/biometrics/BiometricUtils.java:252-256`)
changes the default for desktop builds. When `PackageManager.FEATURE_PC` is
present, `getDefaultPasswordQuality()` returns
`DevicePolicyManager.PASSWORD_QUALITY_ALPHANUMERIC` instead of
`PASSWORD_QUALITY_NUMERIC`. This prompts for an alphanumeric password by default
while retaining the options button to pick another credential type.

---

## 50.21 Android 17 QPR2 Security, Privacy, and System Screens

Android 17 QPR2 adds several flag-gated security, privacy, accessibility, and
peripheral-management screens across `packages/apps/Settings/`.

### 50.21.1 PCC Audit Log Dashboard

The Private Compute Core (PCC) Audit Log Dashboard lives at
`packages/apps/Settings/src/com/android/settings/privacy/pcc/`.
`AndroidManifest.xml:2596-2609` registers `Settings$PccDashboardActivity` for
action `android.settings.PRIVATE_COMPUTE_CORE_AUDIT_LOG_DASHBOARD`, gated by
`com.android.settings.flags.privacy_dashboard_pcc_audit_logs_enabled`.

The package includes `PccDashboardFragment.java` alongside a Kotlin migration
track (`PccDashboardFragmentKotlin.kt`, `PccDashboardScreen.kt`,
`PccDashboardViewModel.kt`, and `AuditLogViewerFragmentKotlin.kt`).
`PccDashboardScreen.kt` exposes the API contract behind both
`Flags.pccKotlinMigrationEnabled()` and
`Flags.privacyDashboardPccAuditLogsEnabled()`. After credential verification,
users can toggle PCC audit logging, switch logging scope, inspect entries, and
export logs as JSON via `PccAuditLogDownloadPreferenceController.kt`.

### 50.21.2 App Lock Settings

App Lock settings live under
`packages/apps/Settings/src/com/android/settings/safetycenter/ui/applock/`. Both
`android.security.app_lock_apis` and `android.security.app_lock_core` gate the
feature (`AppLockPreferenceController.kt`), and `AppLockApiScreen.kt`
additionally checks `Flags.catalystMigration26q4()`.

`AppLockAuthenticationActivity.kt` (`android.settings.APP_LOCK_SETTINGS`,
`AndroidManifest.xml:2623-2636`) enforces a `BiometricPrompt` or device
credential check before launching `AppLockFragment.kt`. The screen pairs a
per-app lock list (`AppLockMainAppListPreferenceController.kt`) with Safety
Center status reporting (`AppLockSafetySource`) and a Private Space promo sheet
(`AppLockPrivateSpacePromoFragment.kt`).

### 50.21.3 Android OS Verification (Binary Transparency)

Android OS Verification lives under
`packages/apps/Settings/src/com/android/settings/binarytransparency/`, gated by
`com.android.settings.flags.enable_binary_transparency_in_safety_center` and
system properties (`android.transparency.enabled` and
`android.transparency.prevalence_url`). `BinaryTransparencyFragment.kt` and
`BinaryTransparencyViewModel.kt` generate a Key Attestation challenge via
`AttestationUtils.kt`, verify the boot digest against the network endpoint, and
display boot state and risk banners.

`BinaryTransparencyFragmentApiScreen.kt` registers the Catalyst API screen when
`Flags.enableBinaryTransparencyInSafetyCenter()` and
`Flags.catalystMigration26q3()` are set. The package also provides
`DeviceIdentifierFragment.kt` and `VerifyAnotherDeviceActivity.kt` for
cross-device verification. Its Setup Wizard Glif flow uses the `Step` enum
(`PRE_REQS`, `SHOW_WEB_ADDRESS`, `SCAN_QR_CODE`, `PROCESSING`, and `RESULT`) to
verify a second device.

### 50.21.4 Accessibility Color Filter

Accessibility Color Filter adds a hue-and-intensity display filter under
`packages/apps/Settings/src/com/android/settings/accessibility/colorfilter/`.
`AndroidManifest.xml:2953-2971` gates `Settings$AccessibilityColorFilterSettingsActivity`
behind `android.view.accessibility.enable_color_filter`.

`ColorFilterFragment.kt` hosts a custom Material `ColorSpectrumSlider.kt` for
hue, an intensity slider, and an interactive `setPeeking()` toggle. The toggle
temporarily disables the filter while users compare the preview.
`ColorFilterApiScreen.kt` exposes the filter toggle, hue, and intensity
preferences through `PreferencesApiScreen` with `WRITE_SECURE_SETTINGS`
permission checks.

### 50.21.5 USB Device Details and Persistent Permissions

`packages/apps/Settings/src/com/android/settings/connecteddevice/usb/UsbDeviceDetailsFragment.java`
displays connected USB device information and the list of apps holding
persistent USB access permissions. Gated by
`android.hardware.usb.flags.enable_persistent_usb_device_permissions`
(`UsbDetailsConnectedDevicesController.java:19,172`), the fragment binds
`UsbDeviceDetailsHeaderController` and
`UsbDeviceDetailsAppsWithPermissionController`. Users can inspect or revoke an
app's saved USB device grant, and the fragment finishes automatically on
`ACTION_USB_DEVICE_DETACHED`.

### 50.21.6 Special App Access, Proactive Assistance, and Connectivity Updates

Several targeted Settings pages and Special App Access controllers arrive or
expand in Android 17 QPR2:

- **Special App Access**: `HidAccess.kt`
  (`src/com/android/settings/spa/app/specialaccess/HidAccess.kt`) adds per-app
  and per-device `HidManager` permission switches behind
  `com.android.hardware.input.hid_api`. `ManageContactsPreferenceController.kt`
  exposes `MANAGE_CONTACTS` under
  `android.permission.flags.manage_contacts_permission_enabled`.
  `ManageAssistantAudio.kt` (`AppStateAssistantAudioBridge.java`,
  `AssistantAudioDetails.java`) gates `MANAGE_ASSISTANT_AUDIO` behind
  `android.media.audio.manage_assistant_audio_permission_special`.
- **Proactive Assistance**: `src/com/android/settings/personalcontext/`
  (`PersonalContextSettings.kt`, `PersonalContextSettingsApiScreen.kt`,
  `PersonalContextAppInclusionFragment.kt`) provides top-level Proactive
  Assistance and app-inclusion settings behind
  `android.service.personalcontext.enable_top_level_setting` and
  `R.bool.config_personalContextSystemSettings`. Paired companion devices also
  expose a per-device proactive assistance trust toggle in
  `AssociatedDeviceProactiveAssistanceController.java` and
  `AssociatedDeviceDetailsApiFirstScreen.kt`.
- **SIM theft protection**: `src/com/android/settings/security/simprotection/`
  adds `ControlAutoSimPinManagementFragment.java`
  (`Settings$ControlAutoSimPinManagementActivity`, action
  `android.telephony.action.SHOW_AUTO_SIM_PIN_MANAGEMENT`, gated by
  `android.security.enable_auto_sim_pin_ui`), `AutoManagedSimPinHelper.java`,
  `SimPinProtectionToggleController.java`, `ShowAutoManagedSimPinController.java`,
  and `DisplaySimPinDialogFragment.java`. These handle biometric-gated PIN
  retrieval when a locked SIM is removed (`EXTRA_SHOW_PIN_DIALOG`) and
  unenrollment PIN flows.
- **Notification Intelligence**: `IntelligencePreferenceFragment.java` and
  `IntelligenceBundlePreferenceApiScreen.kt` (under
  `android.app.Flags.nmContextualDisplayLaunch()` and
  `Flags.catalystMigration26q3()`) add notification intelligence and bundle
  controls via `res/xml/notification_intelligence_settings.xml`.
- **Auracast Quick Settings**: `bluetooth/quicksettings/auracast_mic/`
  (`AuracastMicTileService.kt`, `AuracastMicService.kt`) adds an Auracast live
  microphone QS tile that starts disabled (`android:enabled="false"` at
  `AndroidManifest.xml:6642`). `AuracastMicTileReceiver`
  (`AndroidManifest.xml:6631`, `AuracastMicTileReceiver.kt:49`) enables it when
  `com.android.settings.flags.add_auracast_mic_qs_tile` and LE Audio broadcast
  source support are active. In parallel,
  `bluetooth/quicksettings/audiostream/AuracastTileService.kt` adds an Audio
  Stream QS tile gated by `com.android.settings.flags.leaudio_auracast_eap_qstile`
  (`AndroidManifest.xml:6663-6667`).
- **Expanded Status Bar Settings**: `StatusBarSettings.java`,
  `StatusBarSettingsNotificationApiScreen.kt`, and `res/xml/status_bar_settings.xml`
  add tri-state notification icons (`NotificationIconsPreferenceController`), mute
  and vibrate toggles, and battery percentage behind `android.app.status_bar_settings`.
  `StatusBarAgentIconPreferenceController` adds a digital assistant icon toggle
  behind `android.app.status_bar_agent_icon`.

### 50.21.7 Cellular Security Information and Timeline

The cellular security information and timeline screens live under
`packages/apps/Settings/src/com/android/settings/network/telephony/cellularsecurity/`.
The `com.android.internal.telephony.flags.key_enable_cellular_security_api`
flag (`frameworks/opt/telephony/flags/network.aconfig:126`) gates these screens
and is `ENABLED` and `READ_ONLY` in `cp4a`.

`AndroidManifest.xml:4806-4811` registers `SecurityEventReceiver`
(`SecurityEventReceiver.kt:32-41`) for `Intent.ACTION_BOOT_COMPLETED`. When
`Flags.keyEnableCellularSecurityApi()` is true (`SecurityEventReceiver.kt:34`),
it initializes the singleton `CellularSecurityManager`
(`CellularSecurityManager.kt:43-270`). `CellularSecurityManager` observes
subscription changes and registers a `SecurityTelephonyCallback`
(`CellularSecurityManager.kt:120-250`) implementing `SecurityAlgorithmsListener`,
`CellularIdentifierDisclosedListener`, and `NetworkSecurityEventsListener`. It
stores per-subscription `SecurityAlgorithmUpdate` snapshots in
`securityAlgorithmSparseArray` and keeps recent disclosures and alerts in
bounded `EvictingQueue<CellularSecurityTimeline>` buffers.

In `res/xml/cellular_security.xml:38-43`, `CellularSecurityAlgorithmController`
(`CellularSecurityAlgorithmController.kt:32-50`) gates the `"security_timeline"`
preference using `MobileNetworkUtils.isCellularSecurityAlgorithmSupported(...)`.
`SecurityTimelineFragment` (`SecurityTimelineFragment.kt:29-69`) renders the
per-SIM timeline via `SimSpinnerPreferenceController` and
`SecurityTimelineCategoryController`. `SecurityInformationFragment`
(`SecurityInformationFragment.kt:36-75`, linked from
`Enable2gToggleListController.java:146`) displays per-network encryption details
through `SecurityInfoPreferenceCategoryController`. `SettingsGateway.java:484-485`
allowlists both fragments. At the top-level screen boundary,
`CellularSecuritySettingsFragment`
(`packages/apps/Settings/src/com/android/settings/network/telephony/CellularSecuritySettingsFragment.java:46-120`)
hosts the XML preferences while `CellularSecurityScreenApi`
(`packages/apps/Settings/src/com/android/settings/network/telephony/CellularSecurityScreenApi.kt:26-41`)
binds the Catalyst `PreferencesApiScreen` entry under `Category.SECURITY` behind
`Flags.catalystMigration26q2()`.

### 50.21.8 Pre-Reset E-Money Workflow, App Info, Hearing Devices, and Connected Devices

Additional `cp3a` and `cp4a` controllers cover factory reset, App Info,
Special Access, connected devices, and hearing devices:

- **Pre-factory-reset e-money workflow (`owl_v2_enabled`, `cp3a`)**:
  `FactoryResetPreferenceController`
  (`src/com/android/settings/system/FactoryResetPreferenceController.java:127-173`)
  inserts an e-money wipe step (`executeEmoneyOrSystemReset()`) before
  `Settings$FactoryResetActivity`. When `owl_v2_enabled`
  (`aconfig/settings_globalintl_flag_declarations.aconfig:12`) is true and
  `RegionalCustomizationFeatureProvider.isEmoneyResetServiceAvailable(mContext)`
  returns true, it launches `getEmoneyResetIntent()` via `mEmoneyResetLauncher`
  and logs `ACTION_FACTORY_RESET_ERASE_EMONEY_SERVICES_RESULT` before starting
  system reset.
- **Agent app-interaction access (`ManageAgentAppInteractionAccessPreferenceController`)**:
  Wired in `res/xml/app_info_settings.xml:160`,
  `ManageAgentAppInteractionAccessPreferenceController`
  (`src/com/android/settings/applications/appinfo/ManageAgentAppInteractionAccessPreferenceController.kt:40-65`)
  defaults to `CONDITIONALLY_UNAVAILABLE` to avoid ANRs. When
  `AppInteractionAccessUtil.isAppInteractionAccessEnabled(...)`
  (`AppInteractionAccessUtil.kt:26-34`, gated by
  `android.permission.flags.app_interaction_access_control_enabled`) is true, it
  observes `AppInteractionManager` listeners inside `repeatOnLifecycle` and
  reports the allowed target app count.
- **Registered app store details (`RegisteredAppStoreDetailsPreferenceController`)**:
  `RegisteredAppStoreDetailsPreferenceController`
  (`src/com/android/settings/applications/appinfo/RegisteredAppStoreDetailsPreferenceController.java:35-50`,
  `res/xml/app_info_settings.xml:223`) checks `Flags.registeredAppStore()` and
  `PackageManager.isQualifiedRegisteredAppStore(mPackageName)` to link to the
  store's `RegisteredAppStoreInfo` developer URI.
- **Peripheral customization (`PeripheralCustomizationController`)**:
  `PeripheralCustomizationController`
  (`src/com/android/settings/spa/app/specialaccess/PeripheralCustomizationController.kt:24-27`,
  `res/xml/special_access.xml:215`) gates its Special Access entry behind
  `com.android.hardware.input.Flags.enablePoemInputCustomization()` and opens
  `PeripheralCustomizationAppListProvider.getAppListRoute()` in `SpaActivity`.
- **Associated device screen automation (`AssociatedDeviceScreenAutomationController`)**:
  `AssociatedDeviceScreenAutomationController`
  (`src/com/android/settings/connecteddevice/associateddevice/AssociatedDeviceScreenAutomationController.java:36,124`,
  `res/xml/associated_device_details_fragment.xml:39`) toggles
  `CompanionDeviceManager.TRUST_TYPE_SCREEN_AUTOMATION` on an
  `AssociationInfo`. Availability requires `android.companion.Flags.trustPairing()`
  and `AssociatedDeviceUtil.hasRequestedTrustType(...)`.
- **Hearing device control API screen (`hearing_device_control_api_screen`,
  `cp4a`)**: `HearingDeviceControlApiScreen`
  (`src/com/android/settings/accessibility/hearingdevices/ui/HearingDeviceControlApiScreen.kt:50-105`)
  exposes a parameterized `PreferencesApiScreen` keyed by Bluetooth address. It
  manages presets and ambient volume behind `SettingsFlag.catalystMigration26q3()`
  and `A11yFlag.hearingDeviceControlApiScreen()`.

---

## 50.22 Companion System Apps: `EmergencyInfo` and `StorageManager`

Settings delegates emergency medical profiles, emergency gesture countdowns, and
automatic storage cleanup to two dedicated companion packages outside
`packages/apps/Settings/`.

### 50.22.1 Emergency Information (`packages/apps/EmergencyInfo`)

`packages/apps/EmergencyInfo/` builds the direct-boot-aware `com.android.emergency`
package (`AndroidManifest.xml:17-54`). It keeps user medical details and
emergency contacts accessible from the lock screen (`ViewInfoActivity` in
`view/ViewInfoActivity.java:65-90`) and integrates into Settings'
`CATEGORY_EMERGENCY` dashboard via `EmergencyInfoActivity` (`AndroidManifest.xml:117-146`).

Key components inside `EmergencyInfo` include:

- **Medical info and contacts**: `EditInfoActivity` (`edit/EditInfoActivity.java:51-85`)
  and `EditMedicalInfoFragment` (`edit/EditMedicalInfoFragment.java:40-90`) let
  users edit blood type, allergies, and medical notes. `EmergencyContactManager`
  (`EmergencyContactManager.java:34-120`) queries `ContactsContract` for contact
  names, phone numbers, and photos.
- **Emergency dialer trampoline**: `EmergencyDialerTrampoline`
  (`EmergencyDialerTrampoline.java:27-40`) intercepts
  `android.intent.action.DIAL_EMERGENCY` intents (`AndroidManifest.xml:80-95`)
  and forwards them to the platform dialer in `com.android.phone`.
- **Settings search integration**: `EmergencySearchIndexablesProvider`
  (`EmergencySearchIndexablesProvider.java:32-79`) exposes `R.xml.edit_emergency_info`
  and `R.xml.edit_medical_info` to Settings Intelligence under
  `READ_SEARCH_INDEXABLES` (`AndroidManifest.xml:162-171`).
- **Emergency gesture countdown flow**: Power-button emergency gestures launch
  `EmergencyActionActivity`
  (`EmergencyGestureAction/src/com/android/emergency/action/EmergencyActionActivity.java:36-71`)
  via the `com.android.systemui.action.LAUNCH_EMERGENCY` alias
  (`EmergencyGestureAction/AndroidManifest.xml:36-48`). `EmergencyActionFragment`
  (`EmergencyActionFragment.java:46-200`) runs the warning alarm and countdown
  timer. If the user dismisses the screen before completion, `onStop()` starts
  `EmergencyActionForegroundService` (`EmergencyActionForegroundService.java:46-147`)
  to keep the countdown notification and `AlarmManager` schedule alive. When the
  timer expires, `EmergencyActionBroadcastReceiver`
  (`EmergencyActionBroadcastReceiver.java:32-75`) triggers
  `EmergencyActionUtils.placeEmergencyCall()` (`EmergencyActionUtils.java:38-41`),
  which calls `com.android.settings.emergency`
  (`EmergencyActionContentProvider.java:40-111`) in Settings to place the call
  through `TelecomManager`.

### 50.22.2 Smart Storage Companion (`packages/apps/StorageManager`)

When users tap "Free up space" from `StoragePreferenceScreen` or
`ManageStoragePreferenceController`, Settings dispatches
`StorageManager.ACTION_MANAGE_STORAGE`. On AOSP builds,
`packages/apps/StorageManager/` (`com.android.storagemanager`) handles this
intent with `DeletionHelperActivity`
(`deletionhelper/DeletionHelperActivity.java:44-90`) for interactive cleanup of
cached apps, photos, and downloads. In the background,
`AutomaticStorageManagementJobService`
(`automatic/AutomaticStorageManagementJobService.java:40-120`) runs periodic
idle-maintenance clearing jobs. Chapter 34 (Section 34.28.3) covers the full
`StorageManager` app architecture.

---

## 50.23 Try It: Add a Custom Settings Page

This section walks through a complete custom settings page for the Settings
app. It goes from XML definition through preference controller to search
integration.

### 50.23.1 Step 1: Define the Preference XML

Create a new XML preference screen.  For this example, we will build a
"Custom Lab" page with a toggle and a list preference:

```xml
<!-- res/xml/custom_lab_settings.xml -->
<?xml version="1.0" encoding="utf-8"?>
<PreferenceScreen
    xmlns:android="http://schemas.android.com/apk/res/android"
    xmlns:settings="http://schemas.android.com/apk/res-auto"
    android:title="@string/custom_lab_title">

    <SwitchPreferenceCompat
        android:key="custom_lab_feature_toggle"
        android:title="Enable Lab Feature"
        android:summary="Toggles the experimental lab feature"
        settings:controller="com.android.settings.development.CustomLabToggleController"/>

    <ListPreference
        android:key="custom_lab_mode"
        android:title="Lab Mode"
        android:summary="%s"
        android:entries="@array/custom_lab_mode_entries"
        android:entryValues="@array/custom_lab_mode_values"
        settings:controller="com.android.settings.development.CustomLabModeController"/>

    <Preference
        android:key="custom_lab_info"
        android:title="Lab Information"
        android:summary="Displays information about the custom lab"
        android:selectable="false"/>

</PreferenceScreen>
```

### 50.23.2 Step 2: Create the DashboardFragment

Create a new fragment that extends `DashboardFragment`:

```java
// src/com/android/settings/development/CustomLabFragment.java
package com.android.settings.development;

import android.app.settings.SettingsEnums;
import android.content.Context;
import com.android.settings.R;
import com.android.settings.dashboard.DashboardFragment;
import com.android.settings.search.BaseSearchIndexProvider;
import com.android.settingslib.search.SearchIndexable;

@SearchIndexable
public class CustomLabFragment extends DashboardFragment {

    private static final String TAG = "CustomLabFragment";

    @Override
    protected int getPreferenceScreenResId() {
        return R.xml.custom_lab_settings;
    }

    @Override
    protected String getLogTag() {
        return TAG;
    }

    @Override
    public int getMetricsCategory() {
        return SettingsEnums.PAGE_UNKNOWN;  // Use a proper enum in production
    }

    public static final BaseSearchIndexProvider SEARCH_INDEX_DATA_PROVIDER =
            new BaseSearchIndexProvider(R.xml.custom_lab_settings);
}
```

### 50.23.3 Step 3: Create Preference Controllers

Create a toggle controller that reads/writes a setting:

```java
// src/com/android/settings/development/CustomLabToggleController.java
package com.android.settings.development;

import android.content.Context;
import android.provider.Settings;
import com.android.settings.core.TogglePreferenceController;

public class CustomLabToggleController extends TogglePreferenceController {

    private static final String SETTING_KEY = "custom_lab_feature_enabled";

    public CustomLabToggleController(Context context, String preferenceKey) {
        super(context, preferenceKey);
    }

    @Override
    public int getAvailabilityStatus() {
        return AVAILABLE;
    }

    @Override
    public boolean isChecked() {
        return Settings.System.getInt(mContext.getContentResolver(),
                SETTING_KEY, 0) == 1;
    }

    @Override
    public boolean setChecked(boolean isChecked) {
        return Settings.System.putInt(mContext.getContentResolver(),
                SETTING_KEY, isChecked ? 1 : 0);
    }

    @Override
    public int getSliceHighlightMenuRes() {
        return 0;  // Not used in Slices
    }
}
```

### 50.23.4 Step 4: Register in SettingsGateway

Add the fragment to the `ENTRY_FRAGMENTS` array in `SettingsGateway.java` so
that `SettingsActivity` will accept it:

```java
// SettingsGateway.java
public static final String[] ENTRY_FRAGMENTS = {
    // ... existing entries ...
    CustomLabFragment.class.getName(),
};
```

### 50.23.5 Step 5: Create the Activity Stub

Add an inner class in `Settings.java`:

```java
// Settings.java
public static class CustomLabActivity extends SettingsActivity { /* empty */ }
```

### 50.23.6 Step 6: Declare in AndroidManifest.xml

Add the activity declaration with metadata pointing to the fragment:

```xml
<activity
    android:name="Settings$CustomLabActivity"
    android:label="@string/custom_lab_title"
    android:exported="true">
    <intent-filter android:priority="1">
        <action android:name="android.settings.CUSTOM_LAB_SETTINGS"/>
        <category android:name="android.intent.category.DEFAULT"/>
    </intent-filter>
    <meta-data
        android:name="com.android.settings.FRAGMENT_CLASS"
        android:value="com.android.settings.development.CustomLabFragment"/>
    <meta-data
        android:name="com.android.settings.HIGHLIGHT_MENU_KEY"
        android:value="@string/menu_key_system"/>
</activity>
```

### 50.23.7 Step 7: Add a Link from System Settings

To make the new page accessible, add a preference to an existing XML screen
(e.g., `res/xml/system_dashboard_fragment.xml`):

```xml
<Preference
    android:key="custom_lab"
    android:title="@string/custom_lab_title"
    android:summary="@string/custom_lab_summary"
    android:fragment="com.android.settings.development.CustomLabFragment"/>
```

### 50.23.8 Step 8: Make It Searchable

The `@SearchIndexable` annotation and the `SEARCH_INDEX_DATA_PROVIDER` field
we added in Step 2 are enough.  The compile-time annotation processor
will include the fragment in the search index.

To verify, you can query the index:

```bash
adb shell content query \
  --uri content://com.android.settings/settings/indexables_xml_res \
  | grep custom_lab
```

### 50.23.9 Complete Lifecycle Diagram

```mermaid
flowchart TD
    A[User navigates to System > Custom Lab] --> B[SettingsActivity.onCreate]
    B --> C[getMetaData: FRAGMENT_CLASS = CustomLabFragment]
    C --> D[isValidFragment: check SettingsGateway]
    D --> E[switchToFragment: CustomLabFragment]
    E --> F[CustomLabFragment.onAttach]
    F --> G[Parse custom_lab_settings.xml]
    G --> H[Instantiate CustomLabToggleController via reflection]
    H --> I[Instantiate CustomLabModeController via reflection]
    I --> J[onCreatePreferences: inflate XML]
    J --> K[displayPreference: bind controllers to screen]
    K --> L[updatePreferenceStates: read current values]
    L --> M[User sees Custom Lab page]
    M --> N{User toggles switch}
    N --> O[CustomLabToggleController.setChecked]
    O --> P[Settings.System.putInt]
    P --> Q[ContentResolver.notifyChange]
    Q --> R[Other observers notified]
```

### 50.23.10 Testing Your Custom Page

Run the Settings app on an emulator:

```bash
# Build and flash
m Settings -j$(nproc)
adb install -r $OUT/system_ext/priv-app/Settings/Settings.apk

# Launch the custom page directly
adb shell am start -n com.android.settings/.Settings\$CustomLabActivity

# Or via the action
adb shell am start -a android.settings.CUSTOM_LAB_SETTINGS

# Verify the setting is written
adb shell settings get system custom_lab_feature_enabled
```

You can also test the search integration. Open Settings, tap the search bar,
and type "Lab".  The custom preferences should appear in the
results if the search index has been refreshed.

### 50.23.11 Advanced: Adding a Tile to the Homepage

To inject your page as a tile on the homepage, modify
`res/xml/top_level_settings.xml` to add a `HomepagePreference`:

```xml
<com.android.settings.widget.HomepagePreference
    android:fragment="com.android.settings.development.CustomLabFragment"
    android:icon="@drawable/ic_custom_lab"
    android:key="top_level_custom_lab"
    android:order="50"
    android:title="@string/custom_lab_title"
    android:summary="@string/custom_lab_summary"
    settings:highlightableMenuKey="@string/menu_key_custom_lab"
    settings:controller="com.android.settings.development.CustomLabHomepageController"/>
```

And register the category mapping in `DashboardFragmentRegistry`:

```java
PARENT_TO_CATEGORY_KEY_MAP.put(
    CustomLabFragment.class.getName(), "com.android.settings.category.custom_lab");
```

### 50.23.12 Advanced: OEM Customisation via FeatureFactory

OEMs can customize the Settings app without a fork. They supply
a custom `FeatureFactory`.  The factory provides feature-specific providers:

```
packages/apps/Settings/src/com/android/settings/overlay/FeatureFactory.kt
```

Key extension points include:

| Provider | Purpose |
|----------|---------|
| `DashboardFeatureProvider` | Custom tile binding logic |
| `SearchFeatureProvider` | Custom search indexing |
| `MetricsFeatureProvider` | Custom analytics |
| `SecurityFeatureProvider` | Custom security settings |
| `SupportFeatureProvider` | Custom support/help integration |
| `EnterprisePrivacyFeatureProvider` | MDM integration |

OEMs install their custom factory with a subclass of `SettingsApplication`.
The subclass overrides `getFeatureFactory()` to return a custom
`FeatureFactoryImpl`. The app then calls
`FeatureFactory.setFactory(this, getFeatureFactory())` during
`attachBaseContext`:

```java
// In an OEM SettingsApplication subclass
@Override
protected FeatureFactory getFeatureFactory() {
    return new MyOemFeatureFactoryImpl();
}
```

---

## Summary

The Settings app is one of the most architecturally rich applications in
AOSP.  Its layered design runs from the `SettingsBaseActivity` foundation
through the `DashboardFragment` tile-injection system to the
`SettingsProvider` key-value store. The design demonstrates how a complex user
interface can be built on top of Android's component model. Such an interface
stays extensible to OEMs and third-party developers.

Key takeaways:

1. **SettingsActivity** is a universal fragment host that routes to the
   correct page via `EXTRA_SHOW_FRAGMENT` and validates fragments through
   `SettingsGateway`.

2. **DashboardFragment** merges static XML preferences with dynamically
   injected tiles from the `CategoryManager`. This enables third-party and OEM
   settings integration.

3. **PreferenceControllers** encapsulate the logic for each setting --
   availability, display, click handling, search indexing, and Slice
   support -- in a single testable class.

4. **SettingsProvider** stores all settings as XML key-value files, with
   three namespaces (`System`, `Secure`, `Global`) that differ in scope and
   permission level.  The `call()` API is the fast path for reads and writes.

5. **Search indexing** operates at build time (annotation processing) and
   runtime (dynamic raw data, non-indexable key filtering) to make every
   preference discoverable through Settings Intelligence.

6. **Two-pane layout** via Activity Embedding allows the Settings app to
   provide a tablet-optimized experience using `SplitPairRule` from the
   Jetpack WindowManager library.

7. **Developer Options** is gated behind the 7-tap build-number easter egg,
   credential verification, and an optional biometric identity check. This is
   a layered security model for exposing powerful debugging tools.

8. **CategoryManager** is the authoritative singleton for tile data. It
   applies backward-compatible key mapping, security/privacy merging, sorting,
   and deduplication before tiles reach the UI.

9. **FeatureFactory** provides a clean OEM extension mechanism. Vendors can
   customize search, metrics, support, and security providers without a fork
   of the Settings source tree.

10. **Slices** expose individual settings as remotely embeddable UI
    components. This lets system surfaces like Quick Settings and the Google
    app inline setting controls.

11. **Catalyst** is the Android 17 declarative successor to XML + controllers.
    A screen is a single `@ProvidePreferenceScreen`-annotated `*Screen.kt`
    class. Its `preferenceHierarchy { }` declaration feeds the UI, the search
    index, and the AppFunctions agent surface at once.  A build-time annotation
    processor collects the screens into `PreferenceScreenRegistry`. Each screen
    is gated behind migration flags. New dashboards such as Supervision are built
    natively on it.

12. **Android 17 QPR2 contract validation and new surfaces**:
    `SettingsApiGeneratorTest` enforces `settings_api.json` contracts for
    `PreferencesApiScreen` declarations and AppFunctions device-state endpoints.
    Desktop builds add top-level Bluetooth, reorganized Device & accessories
    categories, and password-by-default LSKF. New flag-gated screens cover PCC
    Audit Logs, App Lock, Binary Transparency, Color Filter, Supervision App
    Limits, USB Device Details, and Cellular Security Information and Timeline.

The next chapter examines AI, AppFunctions, and Computer Control.
It shows how Android exposes app capabilities to on-device AI. It also shows
how Android lets agents drive the system on the user's behalf.

---

## Key Source Files Reference

For easy reference, here is a consolidated list of all key source files
discussed in this chapter:

| File | Purpose |
|------|---------|
| `packages/apps/Settings/src/com/android/settings/SettingsActivity.java` | Fragment host activity |
| `packages/apps/Settings/src/com/android/settings/Settings.java` | 240+ activity stub classes |
| `packages/apps/Settings/src/com/android/settings/core/SettingsBaseActivity.java` | Base activity with toolbar, CategoryMixin |
| `packages/apps/Settings/src/com/android/settings/core/BasePreferenceController.java` | Preference controller base class |
| `packages/apps/Settings/src/com/android/settings/core/gateway/SettingsGateway.java` | Fragment allowlist for security |
| `packages/apps/Settings/src/com/android/settings/dashboard/DashboardFragment.java` | Dashboard fragment base class |
| `packages/apps/Settings/src/com/android/settings/dashboard/DashboardFragmentRegistry.java` | Category key to fragment mapping |
| `packages/apps/Settings/src/com/android/settings/dashboard/DashboardFeatureProviderImpl.java` | Tile binding implementation |
| `packages/apps/Settings/src/com/android/settings/dashboard/CategoryManager.java` | Singleton tile cache and loader |
| `packages/apps/Settings/src/com/android/settings/homepage/SettingsHomepageActivity.java` | Homepage activity with two-pane support |
| `packages/apps/Settings/src/com/android/settings/homepage/TopLevelSettings.java` | Homepage dashboard fragment |
| `packages/apps/Settings/src/com/android/settings/development/DevelopmentSettingsDashboardFragment.java` | Developer options page |
| `packages/apps/Settings/src/com/android/settings/development/DisableUserspaceAoaPreferenceController.java` | Developer toggle to disable userspace AOA |
| `packages/apps/Settings/src/com/android/settings/deviceinfo/BuildNumberPreferenceController.java` | 7-tap easter egg controller |
| `packages/apps/Settings/src/com/android/settings/system/FactoryResetPreferenceController.java` | Pre-reset preparation and e-money wipe workflow |
| `packages/apps/Settings/src/com/android/settings/network/telephony/cellularsecurity/CellularSecurityManager.kt` | Per-subscription cellular security state and timeline cache |
| `packages/apps/Settings/src/com/android/settings/network/telephony/cellularsecurity/SecurityInformationFragment.kt` | Per-network cellular encryption details fragment |
| `packages/apps/Settings/src/com/android/settings/network/telephony/cellularsecurity/SecurityTimelineFragment.kt` | Per-SIM cellular security timeline fragment |
| `packages/apps/Settings/src/com/android/settings/applications/appinfo/ManageAgentAppInteractionAccessPreferenceController.kt` | App Info agent app-interaction access controller |
| `packages/apps/Settings/src/com/android/settings/applications/appinfo/RegisteredAppStoreDetailsPreferenceController.java` | App Info registered app store link controller |
| `packages/apps/Settings/src/com/android/settings/connecteddevice/associateddevice/AssociatedDeviceScreenAutomationController.java` | Companion device screen-automation trust toggle |
| `packages/apps/Settings/src/com/android/settings/spa/app/specialaccess/PeripheralCustomizationController.kt` | Special Access peripheral customization controller |
| `packages/apps/Settings/src/com/android/settings/accessibility/setupwizard/AccessibilitySetupWizardActivity.kt` | SetupLib-based Accessibility Setup Wizard host |
| `packages/apps/Settings/src/com/android/settings/accessibility/hearingdevices/ui/HearingDeviceControlApiScreen.kt` | Parameterized Catalyst screen for hearing device control |
| `packages/apps/Settings/src/com/android/settings/search/BaseSearchIndexProvider.java` | Search index data provider base |
| `packages/apps/Settings/src/com/android/settings/search/SettingsSearchIndexablesProvider.java` | ContentProvider for search indexing |
| `packages/apps/Settings/src/com/android/settings/search/SearchFeatureProvider.java` | Search feature abstraction |
| `packages/apps/Settings/src/com/android/settings/SettingsPreferenceFragment.java` | Base preference fragment |
| `packages/apps/Settings/src/com/android/settings/deviceinfo/aboutphone/MyDeviceInfoFragment.java` | About phone page |
| `packages/apps/Settings/src/com/android/settings/activityembedding/ActivityEmbeddingUtils.java` | Two-pane detection |
| `packages/apps/Settings/src/com/android/settings/CatalystSettingsActivity.kt` | Catalyst screen host activity + fragment |
| `packages/apps/Settings/src/com/android/settings/datausage/DataSaverScreen.kt` | Representative `@ProvidePreferenceScreen` example |
| `packages/apps/Settings/src/com/android/settings/supervision/SupervisionDashboardScreen.kt` | Supervision dashboard (Catalyst) |
| `packages/apps/Settings/src/com/android/settings/supervision/applimits/view/SupervisionManageAllAppsScreen.kt` | Supervision per-app time limits screen |
| `packages/apps/Settings/src/com/android/settings/appfunctions/AbstractDeviceStateAppFunctionService.kt` | AppFunctions device-state service base |
| `packages/apps/Settings/src/com/android/settings/validation/ApiContractModels.kt` | Kotlin serialization models for `settings_api.json` |
| `packages/apps/Settings/tests/robotests/src/com/android/settings/validation/SettingsApiGeneratorTest.kt` | Presubmit contract check for `settings_api.json` |
| `packages/apps/Settings/generate_settings_api_json.sh` | Regenerates `settings_api.json` from Robolectric test output |
| `packages/apps/Settings/settings-api-registry/golden_list_screens.json` | Golden list of migrated Catalyst screens |
| `packages/apps/Settings/src/com/android/settings/utils/DesktopSettingsUtils.kt` | Desktop Settings reorganization and category predicates |
| `packages/apps/Settings/src/com/android/settings/privacy/pcc/PccDashboardScreen.kt` | PCC Audit Log Dashboard Catalyst API screen |
| `packages/apps/Settings/src/com/android/settings/safetycenter/ui/applock/AppLockFragment.kt` | App Lock settings screen |
| `packages/apps/Settings/src/com/android/settings/binarytransparency/BinaryTransparencyFragment.kt` | Android OS Verification screen |
| `packages/apps/Settings/src/com/android/settings/accessibility/colorfilter/ui/ColorFilterFragment.kt` | Accessibility Color Filter screen |
| `packages/apps/Settings/src/com/android/settings/connecteddevice/usb/UsbDeviceDetailsFragment.java` | Connected USB device details and persistent permissions |
| `packages/apps/Settings/src/com/android/settings/development/desktopexperience/DesktopExperiencePreferenceController.java` | Desktop-experience developer toggle |
| `frameworks/base/packages/SettingsLib/Metadata/src/com/android/settingslib/metadata/Annotations.kt` | `@ProvidePreferenceScreen` annotation |
| `frameworks/base/packages/SettingsLib/Metadata/src/com/android/settingslib/metadata/PreferenceScreenRegistry.kt` | Runtime screen-factory registry |
| `frameworks/base/packages/SettingsLib/Metadata/src/com/android/settingslib/metadata/preferencesapi/PreferencesApiScreen.kt` | Declarative API-contract screen base class |
| `packages/apps/Settings/res/xml/top_level_settings.xml` | Homepage XML layout |
| `frameworks/base/packages/SettingsProvider/src/com/android/providers/settings/SettingsProvider.java` | Settings content provider |
| `frameworks/base/packages/SettingsProvider/src/com/android/providers/settings/SettingsState.java` | Per-namespace settings storage |
| `external/setupcompat/main/java/com/google/android/setupcompat/util/WizardManagerHelper.java` | Wizard-manager intent contract: `ACTION_NEXT`, `getNextIntent`, setup-state predicates |
| `external/setupcompat/main/java/com/google/android/setupcompat/util/ResultCodes.java` | Result vocabulary a setup step can return (`RESULT_SKIP`, `RESULT_RETRY`, ...) |
| `external/setupcompat/main/java/com/google/android/setupcompat/internal/TemplateLayout.java` | Template container and the `registerMixin`/`getMixin` mechanism |
| `external/setupcompat/main/java/com/google/android/setupcompat/PartnerCustomizationLayout.java` | Applies partner configuration between the template and the design layer |
| `external/setupcompat/main/java/com/google/android/setupcompat/template/FooterBarMixin.java` | Shared primary/secondary footer buttons |
| `external/setupcompat/partnerconfig/java/com/google/android/setupcompat/partnerconfig/PartnerConfigHelper.java` | Reads OEM chrome overrides from the setup wizard's content provider |
| `external/setupdesign/main/src/com/google/android/setupdesign/GlifLayout.java` | The Glif screen template and the mixins it registers |
| `external/setupdesign/main/src/com/google/android/setupdesign/template/RequireScrollMixin.java` | Requires scroll-to-bottom before the primary button acts |
| `frameworks/opt/setupwizard/library/` | The legacy `com.android.setupwizardlib`, superseded by the two libraries above |
| `packages/apps/Settings/src/com/android/settings/network/telephony/CellularSecuritySettingsFragment.java` | Cellular security top-level fragment |
| `packages/apps/Settings/src/com/android/settings/network/telephony/CellularSecurityScreenApi.kt` | Catalyst API wrapper for cellular security settings |
| `packages/apps/EmergencyInfo/src/com/android/emergency/EmergencyContactManager.java` | Emergency contacts query helper (`ContactsContract`) |
| `packages/apps/EmergencyInfo/src/com/android/emergency/EmergencyDialerTrampoline.java` | `DIAL_EMERGENCY` trampoline to `com.android.phone` |
| `packages/apps/EmergencyInfo/src/com/android/emergency/EmergencySearchIndexablesProvider.java` | Search indexing provider for emergency and medical info |
| `packages/apps/EmergencyInfo/EmergencyGestureAction/src/com/android/emergency/action/EmergencyActionActivity.java` | Emergency gesture countdown host activity |
| `packages/apps/EmergencyInfo/EmergencyGestureAction/src/com/android/emergency/action/service/EmergencyActionForegroundService.java` | Background countdown continuation service |
| `packages/apps/Settings/src/com/android/settings/emergency/EmergencyActionContentProvider.java` | Settings-side emergency call placement provider |
| `packages/apps/StorageManager/src/com/android/storagemanager/automatic/AutomaticStorageManagementJobService.java` | Periodic automatic storage cleanup job (Chapter 34) |
| `packages/apps/StorageManager/src/com/android/storagemanager/deletionhelper/DeletionHelperActivity.java` | Interactive `ACTION_MANAGE_STORAGE` cleanup UI (Chapter 34) |
