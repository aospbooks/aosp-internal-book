# Chapter 31: Multi-User and Profiles

Android is a multi-user operating system. From the moment the device boots, a user
identity (user 0, the system user) is active. The entire framework is built to
isolate data, processes, and permissions along user boundaries. This multi-user
capability powers not only the "Users" screen in Settings but also work profiles,
private spaces, guest accounts, restricted profiles, and clone profiles.

This chapter traces the multi-user architecture through the real AOSP source. It
starts at `UserManagerService` in `system_server`. It then covers user type
definitions, lifecycle management, storage layout, profile isolation, and the user
switching mechanism.

---

## 31.1 Multi-User Architecture

### 31.1.1 Design Foundations

Android's multi-user model is built on Linux's UID-based process isolation:

| Concept | Linux Foundation | Android Extension |
|---|---|---|
| User isolation | UID ranges | Each Android user gets a UID range of 100,000 |
| Process separation | Process namespaces | Each app runs as `uid = userId * 100000 + appId` |
| File isolation | File ownership | Per-user data directories under `/data/user/<userId>/` |
| Storage encryption | dm-crypt | Per-user CE/DE (Credential/Device Encrypted) storage |

For a device with user IDs 0 and 10, an app with appId 10045 runs as:

- User 0: UID 10045
- User 10: UID 1010045

This arithmetic is encoded in `UserHandle`:
```java
public static final int PER_USER_RANGE = 100000;

public static int getUid(int userId, int appId) {
    return userId * PER_USER_RANGE + (appId % PER_USER_RANGE);
}
```

### 31.1.2 Core Classes

```mermaid
classDiagram
    class UserManagerService {
        -mUsers : SparseArray~UserData~
        -mUserTypes : ArrayMap~String, UserTypeDetails~
        -mUsersLock : Object
        -mPackagesLock : Object
        -mUserDataPreparer : UserDataPreparer
        -mSystemPackageInstaller : UserSystemPackageInstaller
        -mUserVisibilityMediator : UserVisibilityMediator
        +createUserInternalUnchecked()
        +removeUser()
        +getUserInfo()
        +getUsers()
        +isUserRunning()
        +isUserVisible()
    }
    class UserData {
        +info : UserInfo
        +account : String
        +userProperties : UserProperties
        +startRealtime : long
        +unlockRealtime : long
    }
    class UserInfo {
        +id : int
        +name : String
        +userType : String
        +flags : int
        +serialNumber : int
        +profileGroupId : int
        +creationTime : long
    }
    class UserTypeDetails {
        -mName : String
        -mBaseType : int
        -mMaxAllowed : int
        -mMaxAllowedPerParent : int
        -mDefaultRestrictions : Bundle
        -mDefaultUserProperties : UserProperties
    }
    class UserTypeFactory {
        +getUserTypes()$ ArrayMap
    }
    class UserDataPreparer {
        +prepareUserData()
        +destroyUserData()
    }
    class UserVisibilityMediator {
        +isUserVisible()
        +getVisibleUsers()
    }

    UserManagerService --> "*" UserData
    UserManagerService --> UserTypeFactory
    UserManagerService --> UserDataPreparer
    UserManagerService --> UserVisibilityMediator
    UserData --> UserInfo
    UserData --> UserProperties
    UserTypeFactory --> "*" UserTypeDetails
```

**Source locations:**

| Class | Path |
|---|---|
| `UserManagerService` | `frameworks/base/services/core/java/com/android/server/pm/UserManagerService.java` |
| `UserTypeFactory` | `frameworks/base/services/core/java/com/android/server/pm/UserTypeFactory.java` |
| `UserTypeDetails` | `frameworks/base/services/core/java/com/android/server/pm/UserTypeDetails.java` |
| `UserDataPreparer` | `frameworks/base/services/core/java/com/android/server/pm/UserDataPreparer.java` |
| `UserVisibilityMediator` | `frameworks/base/services/core/java/com/android/server/pm/UserVisibilityMediator.java` |
| `UserSystemPackageInstaller` | `frameworks/base/services/core/java/com/android/server/pm/UserSystemPackageInstaller.java` |

### 31.1.3 UserManagerService Initialization

`UserManagerService` is the central authority for all user operations. It implements
`IUserManager.Stub` and maintains critical state under multiple locks:

```java
// From UserManagerService.java
public class UserManagerService extends IUserManager.Stub {

    // Lock ordering: mPackagesLock first, then mUsersLock
    private final Object mPackagesLock;
    private final Object mUsersLock = LockGuard.installNewLock(LockGuard.INDEX_USER);
    private final Object mRestrictionsLock = NamedLock.create("mRestrictionsLock");
    private final Object mAppRestrictionsLock = NamedLock.create("mAppRestrictionsLock");

    @GuardedBy("mUsersLock")
    private final SparseArray<UserData> mUsers;

    private final ArrayMap<String, UserTypeDetails> mUserTypes;
}
```

The lock ordering convention is documented in the class:

```
Method naming convention:
- Methods suffixed with "LAr" should be called within the `mAppRestrictionsLock` lock.
- Methods suffixed with "LP" should be called within the `mPackagesLock` lock.
- Methods suffixed with "LR" should be called within the `mRestrictionsLock` lock.
- Methods suffixed with "LU" should be called within the `mUsersLock` lock.
```

### 31.1.4 Persistent Storage

User metadata is stored on disk in `/data/system/users/`:

```
/data/system/users/
    userlist.xml          # List of all users and next serial number
    user.list             # Perfetto user list (plain-text user ids/types for tracing)
    0.xml                 # UserInfo for user 0
    10.xml                # UserInfo for user 10
    11.xml                # UserInfo for user 11
    0/                    # System user (user 0) per-user files
        photo.png         # User avatar
        res_*.xml         # Per-package application restrictions (res_<packageName>.xml)
    10/                   # Secondary user (user 10)
    11/                   # Work profile (user 11)
```

The `userlist.xml` format:

```xml
<users nextSerialNumber="15" version="12">
    <user id="0" />
    <user id="10" />
    <user id="11" />
</users>
```

Each user's XML file (`<id>.xml`) contains:

```xml
<user
    id="10"
    serialNumber="12"
    flags="0x00000810"
    type="android.os.usertype.full.SECONDARY"
    created="1700000000000"
    lastLoggedIn="1700100000000"
    lastEnteredForeground="1700100000000"
    lastLoggedInFingerprint="google/pixel/..." >
    <name>John</name>
    <restrictions />
    <userProperties />
</user>
```

The file attributes directly correspond to `UserManagerService` constants:

```java
// From UserManagerService.java
private static final String ATTR_FLAGS = "flags";
private static final String ATTR_TYPE = "type";
private static final String ATTR_ID = "id";
private static final String ATTR_CREATION_TIME = "created";
private static final String ATTR_LAST_LOGGED_IN_TIME = "lastLoggedIn";
private static final String ATTR_LAST_ENTERED_FOREGROUND_TIME = "lastEnteredForeground";
private static final String ATTR_SERIAL_NO = "serialNumber";
private static final String ATTR_NEXT_SERIAL_NO = "nextSerialNumber";
private static final String ATTR_PROFILE_GROUP_ID = "profileGroupId";
private static final String ATTR_RESTRICTED_PROFILE_PARENT_ID = "restrictedProfileParentId";
```

### 31.1.5 User ID Allocation

User IDs are allocated sequentially starting from `MIN_USER_ID` (10):

```java
// From UserManagerService.java
@VisibleForTesting
static final int MIN_USER_ID = UserHandle.MIN_SECONDARY_USER_ID;  // 10

@VisibleForTesting
static final int MAX_USER_ID = UserHandle.MAX_SECONDARY_USER_ID;  // Integer.MAX_VALUE / 100000 - 1
```

User 0 is always the system user. IDs 1-9 are reserved. Newly created users
get the next available ID. Serial numbers are monotonically increasing and never
reused, even after user deletion, to maintain data provenance:

```java
// Serial numbers are separate from user IDs:
// UserID = 10 might have serialNumber = 12
// If user 10 is deleted, a new user might get ID 10 but serial 15
```

Recently removed user IDs are tracked to prevent premature reuse:

```java
@VisibleForTesting
static final int MAX_RECENTLY_REMOVED_IDS_SIZE = 100;
```

### 31.1.6 User Restrictions

User restrictions are layered from multiple sources:

```mermaid
graph TB
    subgraph "Restriction Sources"
        BASE["Base User Restrictions<br/>UserManager.setUserRestriction"]
        DPL["Device Policy Local<br/>per-user DPM restrictions"]
        DPG["Device Policy Global<br/>device-wide DPM restrictions"]
    end

    BASE --> MERGE["Merge Logic<br/>in updateUserRestrictionsInternalLR"]
    DPL --> MERGE
    DPG --> MERGE
    MERGE --> EFF["Effective User Restrictions<br/>mCachedEffectiveUserRestrictions"]

    EFF --> ENFORCE[Enforced by system services]
```

The service caches effective restrictions separately from base restrictions:

```java
// From UserManagerService.java
@GuardedBy("mRestrictionsLock")
private final RestrictionsSet mBaseUserRestrictions = new RestrictionsSet();

@GuardedBy("mRestrictionsLock")
private final RestrictionsSet mCachedEffectiveUserRestrictions = new RestrictionsSet();
```

Important: when a restriction changes, a new `Bundle` is always created. The existing
one is not mutated, because bundles may be shared between the base and
cached sets.

---

## 31.2 User Types

### 31.2.1 The UserTypeDetails System

Android uses a type-based system for defining user categories. Each type is defined
by `UserTypeDetails` and registered through `UserTypeFactory`.

**Source:** `frameworks/base/services/core/java/com/android/server/pm/UserTypeFactory.java`

```java
// From UserTypeFactory.java
public static ArrayMap<String, UserTypeDetails> getUserTypes() {
    final ArrayMap<String, UserTypeDetails.Builder> builders = getDefaultBuilders();
    // Allow OEM customization via config_user_types XML
    try (XmlResourceParser parser =
             Resources.getSystem().getXml(R.xml.config_user_types)) {
        customizeBuilders(builders, parser);
    }
    // Build all types
    final ArrayMap<String, UserTypeDetails> types = new ArrayMap<>(builders.size());
    for (int i = 0; i < builders.size(); i++) {
        types.put(builders.keyAt(i), builders.valueAt(i).createUserTypeDetails());
    }
    return types;
}
```

OEMs can customize user types by providing `res/xml/config_user_types.xml` to
override default values (max allowed count, restrictions, properties, etc.).

### 31.2.2 AOSP User Type Catalog

The factory registers the following default types:

```mermaid
graph TB
    subgraph "Full Users (Switchable)"
        SYS["USER_TYPE_FULL_SYSTEM<br/>Flags: SYSTEM, FULL, PRIMARY, ADMIN, MAIN<br/>Max: 1"]
        SEC["USER_TYPE_FULL_SECONDARY<br/>Flags: FULL<br/>Max: config-dependent"]
        GUEST["USER_TYPE_FULL_GUEST<br/>Flags: FULL, GUEST, maybe EPHEMERAL<br/>Max: 1"]
        DEMO["USER_TYPE_FULL_DEMO<br/>Flags: FULL, DEMO"]
        REST["USER_TYPE_FULL_RESTRICTED<br/>Flags: FULL, RESTRICTED"]
    end

    subgraph "Profiles (Run within parent)"
        MANAGED["USER_TYPE_PROFILE_MANAGED<br/>Work Profile<br/>Flags: PROFILE, MANAGED_PROFILE"]
        CLONE["USER_TYPE_PROFILE_CLONE<br/>App Cloning<br/>Flags: PROFILE"]
        PRIVATE["USER_TYPE_PROFILE_PRIVATE<br/>Private Space<br/>Flags: PROFILE"]
        COMMUNAL["USER_TYPE_PROFILE_COMMUNAL<br/>Communal Profile<br/>Flags: PROFILE"]
        SUPERV["USER_TYPE_PROFILE_SUPERVISING<br/>Supervised<br/>Flags: PROFILE"]
    end

    subgraph "System Types"
        HEADLESS["USER_TYPE_SYSTEM_HEADLESS<br/>Headless System User<br/>Flags: SYSTEM"]
    end

    style SYS fill:#e3f2fd
    style MANAGED fill:#e8f5e9
    style PRIVATE fill:#fce4ec
    style GUEST fill:#fff3e0
```

**Detailed type specifications from source:**

| Type Constant | Base Type | Max | Parent Required | Key Properties |
|---|---|---|---|---|
| `USER_TYPE_FULL_SYSTEM` | `FLAG_SYSTEM | FLAG_FULL` | 1 | No | Primary, Admin, Main user |
| `USER_TYPE_FULL_SECONDARY` | `FLAG_FULL` | Config | No | Standard secondary user |
| `USER_TYPE_FULL_GUEST` | `FLAG_FULL` | 1 | No | May be ephemeral |
| `USER_TYPE_FULL_DEMO` | `FLAG_FULL` | 3 | No | Demo/kiosk mode |
| `USER_TYPE_FULL_RESTRICTED` | `FLAG_FULL` | Config | No | Restricted profile |
| `USER_TYPE_FULL_DEDICATED_TASK` | `FLAG_FULL` | 1 | No | Single-task kiosk session (flagged) |
| `USER_TYPE_PROFILE_MANAGED` | `FLAG_PROFILE` | Config | Yes | Work profile |
| `USER_TYPE_PROFILE_CLONE` | `FLAG_PROFILE` | 1/parent | Yes | App cloning |
| `USER_TYPE_PROFILE_PRIVATE` | `FLAG_PROFILE` | 1 | Yes | Private Space |
| `USER_TYPE_PROFILE_COMMUNAL` | `FLAG_PROFILE` | 1 | No | Shared communal |
| `USER_TYPE_PROFILE_SUPERVISING` | `FLAG_PROFILE` | 1 | No | Supervised user |
| `USER_TYPE_PROFILE_TEST` | `FLAG_PROFILE` | 4 (2/parent) | Yes | Debug-only profile |
| `USER_TYPE_SYSTEM_HEADLESS` | `FLAG_SYSTEM` | 1 | No | Headless system user mode |

`USER_TYPE_PROFILE_TEST` is registered only on `Build.IS_DEBUGGABLE` builds (see
`getDefaultBuilders()` in `UserTypeFactory.java`); it borrows the managed-profile
badges and exists purely for instrumentation. `USER_TYPE_FULL_DEDICATED_TASK`
(gated by `android.multiuser.Flags.kioskUser()`, replacing earlier kiosk-user
naming) defines a single-task full user hidden from the user switcher. The
catalog above reflects the default builders registered in `getDefaultBuilders()`.

### 31.2.3 Full System User

The system user (user 0) is special. In traditional (non-headless) mode:

```java
// From UserTypeFactory.java
private static UserTypeDetails.Builder getDefaultTypeFullSystem() {
    return new UserTypeDetails.Builder()
            .setName(USER_TYPE_FULL_SYSTEM)
            .setBaseType(FLAG_SYSTEM | FLAG_FULL)
            .setDefaultUserInfoPropertyFlags(FLAG_PRIMARY | FLAG_ADMIN | FLAG_MAIN)
            .setMaxAllowed(1)
            .setDefaultRestrictions(getDefaultSystemUserRestrictions());
}
```

It is always user ID 0, always exists, cannot be removed, and is the first user to
start during boot. In headless system user mode (HSUM, used on automotive), user 0
runs but is not visible to the human operator. An actual human user is started on
top.

### 31.2.4 Secondary Users

Standard secondary users are full users that can be switched to:

```java
private static UserTypeDetails.Builder getDefaultTypeFullSecondary() {
    return new UserTypeDetails.Builder()
            .setName(USER_TYPE_FULL_SECONDARY)
            .setBaseType(FLAG_FULL)
            .setMaxAllowed(getDefaultMaxAllowedForSwitchableTypes())
            .setDefaultRestrictions(getDefaultSecondaryUserRestrictions());
}
```

`getDefaultMaxAllowedForSwitchableTypes()` returns `getMaxSwitchableUsers() - 1`
(it ties the per-type cap to the device-wide switchable-user budget). The same
helper supplies the cap for clone and restricted profiles.

Default restrictions for secondary users:

- `DISALLOW_OUTGOING_CALLS` = true
- `DISALLOW_SMS` = true

These can be lifted by the admin user.

### 31.2.5 Guest User

The guest user is designed for temporary device sharing:

```java
private static UserTypeDetails.Builder getDefaultTypeFullGuest() {
    final boolean ephemeralGuests = Resources.getSystem()
            .getBoolean(com.android.internal.R.bool.config_guestUserEphemeral);
    final int flags = FLAG_GUEST | (ephemeralGuests ? FLAG_EPHEMERAL : 0);

    return new UserTypeDetails.Builder()
            .setName(USER_TYPE_FULL_GUEST)
            .setBaseType(FLAG_FULL)
            .setDefaultUserInfoPropertyFlags(flags)
            .setEnabled(getMaxSwitchableUsers() > 1 ? 1 : 0)
            .setMaxAllowed(1)
            .setDefaultRestrictions(getDefaultGuestUserRestrictions());
}
```

Key guest properties:

- Only one guest allowed at a time
- Can be ephemeral (data wiped on exit, controlled by `config_guestUserEphemeral`)
- Inherits secondary user restrictions plus additional ones. `getDefaultGuestUserRestrictions()`
  adds `DISALLOW_INSTALL_UNKNOWN_SOURCES` and `DISALLOW_CONFIG_CREDENTIALS`, and
  adds either `DISALLOW_CONFIG_WIFI_SHARED` or `DISALLOW_CONFIG_WIFI` depending on
  the `android.multiuser.Flags.userRestrictionConfigWifiSharedPrivate()` flag
- Disabled on single-user devices (`setEnabled(getMaxSwitchableUsers() > 1 ? 1 : 0)`)

### 31.2.6 Managed Profile (Work Profile)

Work profiles are the most widely used profile type, managed by a device policy
controller (DPC):

```java
private static UserTypeDetails.Builder getDefaultTypeProfileManaged() {
    return new UserTypeDetails.Builder()
            .setName(USER_TYPE_PROFILE_MANAGED)
            .setBaseType(FLAG_PROFILE)
            .setDefaultUserInfoPropertyFlags(FLAG_MANAGED_PROFILE)
            .setMaxAllowed(getMaxManagedProfiles())
            .setMaxAllowedPerParent(getMaxManagedProfiles())
            .setProfileParentRequired(true)
            // ... badges, labels, colors
            .setDefaultUserProperties(new UserProperties.Builder()
                    .setStartWithParent(true)
                    .setShowInLauncher(UserProperties.SHOW_IN_LAUNCHER_SEPARATE)
                    .setShowInSettings(UserProperties.SHOW_IN_SETTINGS_SEPARATE)
                    .setShowInQuietMode(UserProperties.SHOW_IN_QUIET_MODE_PAUSED)
                    .setShowInSharingSurfaces(
                            UserProperties.SHOW_IN_SHARING_SURFACES_SEPARATE)
                    .setCredentialShareableWithParent(true));
}
```

Properties explained:

- `startWithParent=true`: Profile starts automatically when parent user starts
- `SHOW_IN_LAUNCHER_SEPARATE`: Work apps appear with a badge in the launcher
- `SHOW_IN_QUIET_MODE_PAUSED`: When quiet mode is on, apps show as paused
- `credentialShareableWithParent=true`: Screen lock can be shared with parent

### 31.2.7 Clone Profile

Clone profiles allow running a second instance of an app (typically messaging apps):

```java
private static UserTypeDetails.Builder getDefaultTypeProfileClone() {
    return new UserTypeDetails.Builder()
            .setName(USER_TYPE_PROFILE_CLONE)
            .setBaseType(FLAG_PROFILE)
            .setMaxAllowedPerParent(1)
            .setProfileParentRequired(true)
            .setDefaultUserProperties(new UserProperties.Builder()
                    .setStartWithParent(true)
                    .setShowInLauncher(UserProperties.SHOW_IN_LAUNCHER_WITH_PARENT)
                    .setShowInSettings(UserProperties.SHOW_IN_SETTINGS_WITH_PARENT)
                    .setInheritDevicePolicy(
                            UserProperties.INHERIT_DEVICE_POLICY_FROM_PARENT)
                    .setUseParentsContacts(true)
                    .setMediaSharedWithParent(true)
                    .setCredentialShareableWithParent(true)
                    .setDeleteAppWithParent(true));
}
```

Notable clone-specific properties:

- `SHOW_IN_LAUNCHER_WITH_PARENT`: Appears alongside parent apps (not in separate tab)
- `useParentsContacts=true`: Uses parent's contacts database
- `mediaSharedWithParent=true`: Shares media storage with parent
- `deleteAppWithParent=true`: Cloned apps are removed when parent removes them

### 31.2.8 Restricted Profiles

Restricted profiles (mostly used on tablets) run on a shared data set with the
parent but with restricted access:

```java
private static UserTypeDetails.Builder getDefaultTypeFullRestricted() {
    return new UserTypeDetails.Builder()
            .setName(USER_TYPE_FULL_RESTRICTED)
            .setBaseType(FLAG_FULL)
            .setDefaultUserInfoPropertyFlags(FLAG_RESTRICTED)
            .setMaxAllowed(getDefaultMaxAllowedForSwitchableTypes())
            .setProfileParentRequired(false) // a "parent", but not a profile parent
            .setDefaultRestrictions(null);
}
```

Unlike profiles, restricted users are full users (separately switchable) but they
have a "restricted profile parent" that controls which apps and content they can
access.

### 31.2.9 User Type Properties (UserProperties)

`UserProperties` encapsulates display and behavior properties for each user type:

| Property | Values | Purpose |
|---|---|---|
| `startWithParent` | boolean | Auto-start when parent starts |
| `showInLauncher` | `NO`, `WITH_PARENT`, `SEPARATE` | How apps appear in launcher |
| `showInSettings` | `NO`, `WITH_PARENT`, `SEPARATE` | How the profile appears in Settings |
| `showInQuietMode` | `DEFAULT`, `PAUSED`, `HIDDEN` | App appearance when profile is quiet |
| `showInSharingSurfaces` | `NO`, `WITH_PARENT`, `SEPARATE` | Visibility in share sheet |
| `credentialShareableWithParent` | boolean | Can share screen lock with parent |
| `mediaSharedWithParent` | boolean | Shares media storage |
| `inheritDevicePolicy` | `NO`, `FROM_PARENT` | Whether DPM policies inherit |
| `crossProfileIntentFilterAccessControl` | levels | Who can modify cross-profile intents |
| `crossProfileContentSharingStrategy` | strategies | Content sharing rules |
| `profileApiVisibility` | `VISIBLE`, `HIDDEN` | Whether visible to profile query APIs |
| `authAlwaysRequiredToDisableQuietMode` | boolean | Require auth to unlock profile |
| `deleteAppWithParent` | boolean | Remove apps when parent removes them |
| `itemsRestrictedOnHomeScreen` | boolean | Restrict home screen items |
| `showInUserSwitcher` | `NO`, `YES` | Visibility in user switcher UI |
| `acceptSharedTokens` | boolean | Accept shared tokens (AAOS Slim Profiles) |

---

## 31.3 User Lifecycle

### 31.3.1 User Creation

User creation flows through `createUserInternalUnchecked()`, a central method
handling all user types:

```mermaid
sequenceDiagram
    participant Caller as Caller (Settings, DPM, shell)
    participant UMS as UserManagerService
    participant UDP as UserDataPreparer
    participant PM as PackageManagerService
    participant SM as StorageManager
    participant LL as Lifecycle Listeners

    Caller->>UMS: createUser(name, userType, flags)
    UMS->>UMS: Validate type, check limits
    UMS->>UMS: Allocate user ID, serial number
    UMS->>UMS: Create UserInfo, write to disk
    UMS->>UDP: prepareUserData(userInfo, flags)
    UDP->>SM: Create CE/DE directories
    UMS->>PM: createNewUser(userId, installablePackages, disallowedPackages)
    UMS->>LL: onUserCreated(userInfo)
    UMS-->>Caller: UserInfo
```

The creation method performs extensive validation:

```java
// From UserManagerService.java (simplified)
@NonNull UserInfo createUserInternalUnchecked(
        @Nullable String name, @NonNull String userType,
        @UserInfoFlag int flags, @UserIdInt int parentId,
        boolean preCreate, @Nullable String[] disallowedPackages,
        @Nullable Object token) throws UserManager.CheckedUserOperationException {

    // 1. Validate user type exists and is enabled
    final UserTypeDetails userTypeDetails = mUserTypes.get(userType);

    // 2. Check max users limit
    // 3. Check max profiles per parent limit
    // 4. Check device storage capacity

    // 5. Allocate new user ID
    userId = getNextAvailableId();

    // 6. Create UserInfo
    UserInfo userInfo = new UserInfo(userId, name, null, flags, userType);
    userInfo.serialNumber = mNextSerialNumber++;
    userInfo.creationTime = getCreationTime();
    userInfo.profileGroupId = parentId;

    // 7. Create UserData wrapper
    final UserData userData = new UserData();
    userData.info = userInfo;
    userData.userProperties = new UserProperties(
            userTypeDetails.getDefaultUserPropertiesReference());

    // 8. Store in memory and write to disk
    synchronized (mUsersLock) {
        mUsers.put(userId, userData);
    }
    writeUserLP(userData);
    writeUserListLP();

    // 9. Prepare storage
    mUserDataPreparer.prepareUserData(userInfo, storageFlags);

    // 10. Install the system packages appropriate for this user type
    mPm.createNewUser(userId,
            mSystemPackageInstaller.getInstallablePackagesForUserType(userType),
            disallowedPackages);

    // 11. Notify listeners
    for (UserLifecycleListener listener : mUserLifecycleListeners) {
        listener.onUserCreated(userInfo, token);
    }

    return userInfo;
}
```

#### Avatar Selection Integration (`packages/apps/AvatarPicker`)

During user creation and profile setup, `packages/apps/AvatarPicker/` supplies
the standalone avatar picker UI (`com.android.avatarpicker`,
`packages/apps/AvatarPicker/Android.bp:17-115`). Its shared `AvatarProviderLib`
library provides the Compose picker UI, repository layer, and result handling.

- **Settings and user-creation flow**: `SettingsLib`'s
  `EditUserPhotoController` (`frameworks/base/packages/SettingsLib/src/com/android/settingslib/users/EditUserPhotoController.java:64-68, 131-141`),
  used by `CreateUserDialogController` and `EditUserInfoController`, launches
  `com.android.avatarpicker.FULL_SCREEN_ACTIVITY` targeting
  `AvatarPickerActivity` (`AvatarPickerActivity.kt:50-125`).
  `GroupedSelectableItemsUseCaseImpl` (`GroupedSelectableItemsUseCaseImpl.kt:27-50`)
  combines camera capture, photo picker selection, colored default icons, and
  illustrations, returning either `EXTRA_DEFAULT_ICON_TINT_COLOR` or a cropped
  image URI.
- **Setup Wizard flow**: `AvatarPickerSetupWizardActivity`
  (`AvatarPickerSetupWizardActivity.kt:62-202`, `AndroidManifest.xml:45-55`)
  handles `com.android.avatarpicker.SETUP_WIZARD_ACTIVITY` inside a SetupDesign
  `GlifLayout`. It filters out `CAMERA` and `PHOTO_PICKER` items during initial
  provisioning (`lines 104-126`).

### 31.3.2 User ID Allocation

New user IDs are assigned by finding the next unused ID:

```java
// Simplified from getNextAvailableId() / scanNextAvailableIdLU()
private int getNextAvailableId() {
    synchronized (mUsersLock) {
        // Scan for the smallest ID >= MIN_USER_ID that is neither in mUsers
        // nor in mRemovingUserIds (every id removed since boot)
        for (int i = MIN_USER_ID /* 10 */; i < MAX_USER_ID; i++) {
            if (mUsers.indexOfKey(i) < 0 && !mRemovingUserIds.get(i)) {
                return i;
            }
        }
        // All ids exhausted: recycle removed ids, keeping only
        // mRecentlyRemovedIds (an LRU list of the most recently removed
        // ids, capped at MAX_RECENTLY_REMOVED_IDS_SIZE) off-limits,
        // then rescan. If even that fails:
        throw new IllegalStateException("No user id available!");
    }
}
```

### 31.3.3 Pre-Created Users

For faster user creation (e.g., quick guest setup), Android supports pre-creating
users in advance:

```java
// From UserManagerService.java
private static final String ATTR_PRE_CREATED = "preCreated";
private static final String ATTR_CONVERTED_FROM_PRE_CREATED = "convertedFromPreCreated";
```

Pre-created users have storage prepared but are not yet associated with a real person.
When a new user is needed, the system converts a pre-created user instead of creating
one from scratch. This avoids the latency of storage preparation and package
installation. In Android 17 QPR2 (`cp4a`), `disable_precreated_users` retires
this mechanism (§31.10.10).

### 31.3.4 User Starting and Running States

A user goes through several states after creation:

```mermaid
stateDiagram-v2
    [*] --> CREATED : createUser
    CREATED --> BOOTING : startUser
    BOOTING --> RUNNING_LOCKED : User process started<br/>DE storage unlocked
    RUNNING_LOCKED --> RUNNING_UNLOCKED : Credential entered<br/>CE storage unlocked

    RUNNING_UNLOCKED --> STOPPING : stopUser
    STOPPING --> SHUTDOWN : All activities stopped
    SHUTDOWN --> [*]

    RUNNING_UNLOCKED --> RUNNING_UNLOCKED : Switch away, stays running

    note right of RUNNING_LOCKED
        Apps can access DE storage only.
        CE-encrypted data is inaccessible.
    end note

    note right of RUNNING_UNLOCKED
        Full access to CE and DE storage.
        All apps functional.
    end note
```

The states are tracked through `UserState`:

```java
// From UserState.java (frameworks/base/services/core/java/com/android/server/am/)
public class UserState {
    public final static int STATE_BOOTING = 0;
    public final static int STATE_RUNNING_LOCKED = 1;
    public final static int STATE_RUNNING_UNLOCKING = 2;
    public final static int STATE_RUNNING_UNLOCKED = 3;
    public final static int STATE_STOPPING = 4;
    public final static int STATE_SHUTDOWN = 5;
}
```

### 31.3.5 User Removal

User removal is a multi-step process:

```mermaid
sequenceDiagram
    participant Admin as Admin / Settings
    participant UMS as UserManagerService
    participant AM as ActivityManager
    participant PM as PackageManager
    participant SM as StorageManager
    participant LL as Lifecycle Listeners

    Admin->>UMS: removeUser(userId)
    UMS->>UMS: Verify not system user, not current user

    Note over UMS: Mark user as partial (being removed)
    UMS->>UMS: Set FLAG_DISABLED, mark partial

    UMS->>AM: stopUser(userId)
    Note over AM: Stop all processes for user

    UMS->>PM: cleanUpUser(userId)
    Note over PM: Remove per-user package data

    UMS->>SM: destroyUserStorage(userId)
    Note over SM: Delete /data/user/userId, /data/user_de/userId

    UMS->>UMS: removeUserInfo(userId)
    Note over UMS: Remove from mUsers, delete XML

    UMS->>LL: Broadcast ACTION_USER_REMOVED
```

Key safety checks:

- Cannot remove user 0 (system user)
- Cannot remove the currently foreground user (must switch first)
- Profiles are removed when their parent is removed
- The `partial` flag prevents partially-removed users from being used

```java
// From UserManagerService.java
public boolean removeUser(@UserIdInt int userId) {
    Slog.i(LOG_TAG, "removeUser u" + userId);
    // ... permission checks
    return removeUserWithProfilesUnchecked(userId);
}

private boolean removeUserWithProfilesUnchecked(@UserIdInt int userId) {
    // Remove all profiles of this user first
    synchronized (mUsersLock) {
        for (int i = mUsers.size() - 1; i >= 0; i--) {
            UserInfo profile = mUsers.valueAt(i).info;
            if (profile.profileGroupId == userId && profile.id != userId) {
                removeUserUnchecked(profile.id);
            }
        }
    }
    return removeUserUnchecked(userId);
}
```

### 31.3.6 Lifecycle Listeners

System services register as user lifecycle listeners to react to user events:

```java
// From UserManagerInternal.java
public interface UserLifecycleListener {
    default void onUserCreated(UserInfo user, Object token) {}
    default void onUserRemoved(UserInfo user) {}
}
```

The listeners are notified synchronously during user creation:

```java
// From UserManagerService.java
synchronized (mUserLifecycleListeners) {
    for (int i = 0; i < mUserLifecycleListeners.size(); i++) {
        mUserLifecycleListeners.get(i).onUserCreated(userInfo, token);
    }
}
```

---

## 31.4 Work Profiles

### 31.4.1 Work Profile Architecture

Work profiles are the cornerstone of Android enterprise. They create an isolated
environment within a personal user for corporate apps and data:

```mermaid
graph TB
    subgraph "User 0 (Personal)"
        PA[Personal Apps]
        PD["Personal Data<br/>/data/user/0/"]
    end

    subgraph "User 11 (Work Profile, parent=0)"
        WA["Work Apps<br/>with badge icon"]
        WD["Work Data<br/>/data/user/11/"]
        DPC[Device Policy Controller]
    end

    PA -.->|"Cross-profile intents<br/>filtered"| WA
    WA -.->|"Cross-profile intents<br/>filtered"| PA

    style PA fill:#e3f2fd
    style WA fill:#e8f5e9
    style DPC fill:#fff9c4
```

### 31.4.2 Profile Group

Users in the same profile group share a profile group ID equal to the parent user's
ID. This is stored in `UserInfo.profileGroupId`:

```java
// User 0: profileGroupId = 0 (or NO_PROFILE_GROUP_ID)
// Work profile (user 11): profileGroupId = 0
// Private profile (user 12): profileGroupId = 0
```

`UserManagerService.isSameProfileGroup()` checks this relationship:

```java
public boolean isSameProfileGroup(int userId, int otherUserId) {
    synchronized (mUsersLock) {
        UserInfo user = getUserInfoLU(userId);
        UserInfo other = getUserInfoLU(otherUserId);
        return user != null && other != null
                && user.profileGroupId != UserInfo.NO_PROFILE_GROUP_ID
                && user.profileGroupId == other.profileGroupId;
    }
}
```

### 31.4.3 Cross-Profile Intent Filters

Communication between personal and work profiles is controlled through cross-profile
intent filters. These are pre-configured per user type:

```java
// From UserTypeFactory.java
.setDefaultCrossProfileIntentFilters(getDefaultManagedCrossProfileIntentFilter())
```

Default managed profile cross-profile intent filters allow:

- Opening web URLs from work in personal browser
- Sharing content between profiles (when policy allows)
- Opening system settings
- Handling phone calls and contacts

The access control level determines who can modify these filters:

```java
.setCrossProfileIntentFilterAccessControl(
        UserProperties.CROSS_PROFILE_INTENT_FILTER_ACCESS_LEVEL_SYSTEM)
```

Levels include:

- `SYSTEM`: Only the system can modify cross-profile filters
- `SYSTEM_ADD_ONLY`: System can add, no one can remove
- Standard: Apps with appropriate permissions can modify

### 31.4.4 Cross-Profile Data Sharing

Data sharing between personal and work profiles is controlled by multiple mechanisms:

```mermaid
graph LR
    subgraph "Sharing Controls"
        INTENTS["Intent Filters<br/>DefaultCrossProfileIntentFilter"]
        CONTACTS["Contact Sharing<br/>CrossProfileCallerIdProvider"]
        CLIPBOARD["Clipboard<br/>crossProfileContentSharingStrategy"]
        CALENDAR["Calendar Sharing<br/>CrossProfileCalendarProvider"]
    end

    DPM[DevicePolicyManager] -->|Sets policies| INTENTS
    DPM -->|Controls| CONTACTS
    DPM -->|Controls| CLIPBOARD
    DPM -->|Controls| CALENDAR
```

### 31.4.5 Quiet Mode

Work profiles support "quiet mode" -- a paused state where work apps are suspended:

The public entry point `requestQuietModeEnabled()` validates the caller and
flags, then delegates to `setQuietModeEnabled()`. That method toggles
`FLAG_QUIET_MODE` on the profile's `UserInfo` and stops or starts the profile:

```java
// From UserManagerService.java (simplified)
private void setQuietModeEnabled(@UserIdInt int userId, boolean enableQuietMode,
        IntentSender target, @Nullable String callingPackage) {
    // ... verify userId is a profile and quiet mode actually changes
    profile.flags ^= UserInfo.FLAG_QUIET_MODE;  // toggle the flag
    writeUserLP(profileUserData);               // persist to <id>.xml

    if (enableQuietMode) {
        stopUserForQuietMode(userId);           // stop the profile's apps
        // Apps will show as "paused" in launcher
    } else {
        // Restart the profile; `target` is fired once it is unlocked
        ActivityManager.getService().startProfileWithListener(userId, callback);
    }
    // ... broadcast profile availability changes
}
```

The `showInQuietMode` property controls visual behavior:

- `SHOW_IN_QUIET_MODE_PAUSED`: Apps visible but greyed out (work profile)
- `SHOW_IN_QUIET_MODE_HIDDEN`: Apps completely hidden (private space)
- `SHOW_IN_QUIET_MODE_DEFAULT`: System default behavior

### 31.4.6 Work Profile Badges

Work apps are visually distinguished through badges. The badge configuration comes
from `UserTypeDetails`:

```java
// Managed profile badge configuration (from UserTypeFactory.java)
.setIconBadge(R.drawable.ic_corp_icon_badge_case)          // Briefcase overlay
.setBadgePlain(R.drawable.ic_corp_badge_case)               // Simple badge
.setBadgeNoBackground(R.drawable.ic_corp_badge_no_background)
.setStatusBarIcon(R.drawable.stat_sys_managed_profile_status)
.setBadgeLabels(
        R.string.managed_profile_label_badge,     // "Work"
        R.string.managed_profile_label_badge_2,   // "Work 2"
        R.string.managed_profile_label_badge_3)   // "Work 3"
.setBadgeColors(
        R.color.profile_badge_1,
        R.color.profile_badge_2,
        R.color.profile_badge_3)
```

The badge index is stored in `UserInfo.profileBadge` and supports up to 3 managed
profiles on debug builds.

### 31.4.7 Work Profile Creation via DevicePolicyManager

`UserManagerService.createProfileForUserWithThrow()` is the low-level mechanism.
Its `createProfileForUserEvenWhenDisallowedWithThrow()` variant is what DPMS
actually invokes. However, work profiles are typically created through the
**Device Policy Manager** provisioning flow. This is what enterprise MDM solutions and the Setup Wizard
invoke:

#### Provisioning Flow

```mermaid
sequenceDiagram
    participant MDM as MDM / Setup Wizard
    participant DPM as DevicePolicyManagerService
    participant UMS as UserManagerService
    participant PM as PackageManagerService
    participant AM as ActivityManagerService

    MDM->>DPM: createManagedProfile(admin, name)
    DPM->>DPM: Log ACTION_PROVISION_MANAGED_PROFILE
    DPM->>UMS: createProfileForUserEvenWhenDisallowedWithThrow(name, type, parentId)
    UMS->>UMS: Allocate user ID via getNextAvailableId()
    UMS->>UMS: Create UserInfo with profileGroupId = parentId
    UMS->>UMS: Write /data/system/users/N.xml
    UMS->>PM: createNewUser(userId, installablePackages, disallowedPackages)
    PM-->>UMS: Packages installed
    UMS-->>DPM: Return UserHandle
    DPM->>DPM: Set admin DPC as profile owner
    DPM->>AM: startUserInBackground(userId)
    AM-->>MDM: Profile ready
```

```java
// Source: frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyManagerService.java:22567
public UserHandle createManagedProfile(
        @NonNull ManagedProfileProvisioningParams provisioningParams,
        @NonNull String callerPackage) {
    // The admin component comes from
    // provisioningParams.getProfileAdminComponentName();
    // delegates to createManagedProfileInternal()
}

// Line 22581
private UserHandle createManagedProfileInternal(
        @NonNull ManagedProfileProvisioningParams provisioningParams,
        @NonNull CallerIdentity caller) {
    // 1. Log provisioning action
    // 2. Call UserManager.createProfileForUserEvenWhenDisallowedWithThrow()
    // 3. Set up admin DPC as profile owner
    // 4. Store seed account if provided
}
```

The separate `createAndManageUser()` method (line 12650) does *not* create a
work profile. It is a device-owner-only operation. It creates a new full
secondary user (`USER_TYPE_FULL_SECONDARY`, or `USER_TYPE_FULL_DEMO` in demo
mode) via `UserManagerInternal.createUserEvenWhenDisallowed()`. Then it sets the
caller's component as that user's profile owner. It is blocked in headless
single-user mode.

### 31.4.8 Work Profile Lifecycle Management

#### Profile States

A work profile cycles through several states during its lifetime:

```mermaid
stateDiagram-v2
    direction LR
    [*] --> Creating: createManagedProfile
    Creating --> Running: startUserInBackground
    Running --> Paused: Enable quiet mode
    Paused --> Running: Disable quiet mode
    Running --> Removing: removeUser
    Paused --> Removing: removeUser
    Removing --> [*]: cleanup complete
```

#### Quiet Mode (Pause/Resume)

The Quiet Mode API lets users pause their work profile without removing it.
This is surfaced as "Pause work apps" in Settings and the work tab toggle in
the launcher:

```java
// Source: frameworks/base/core/java/android/os/UserManager.java:6051
public boolean requestQuietModeEnabled(
        boolean enableQuietMode,
        @NonNull UserHandle userHandle,
        IntentSender target,
        int flags)
```

When quiet mode is **enabled**:

1. `UserManagerService.setQuietModeEnabled()` sets `FLAG_QUIET_MODE` on the
   `UserInfo`
2. `stopUserForQuietMode()` stops all processes in the profile
3. `killForegroundAppsForUser()` terminates visible apps
4. `broadcastProfileAvailabilityChanges()` notifies the system
5. Launcher grays out work apps and shows a "Work apps paused" banner

When quiet mode is **disabled**:

1. If the profile has a separate lock, a credential dialog may appear
2. `startProfileWithListener()` starts the profile user
3. All work apps become available again
4. Notifications resume delivery

```java
// Source: frameworks/base/services/core/java/com/android/server/pm/UserManagerService.java:2612
private void setQuietModeEnabled(int userId, boolean enableQuietMode,
        IntentSender target, String callingPackage) {
    // Toggle FLAG_QUIET_MODE
    // Stop or start the profile
    // Broadcast availability changes
}
```

The public entry point `requestQuietModeEnabled()` (line 2454) takes a
`@QuietModeFlag int flags` and rejects a non-null `target` when *enabling* quiet
mode. A target only makes sense when disabling and waiting for unlock.

#### Quiet Mode Flags

Two flags control special quiet mode behavior (defined in
`frameworks/base/core/java/android/os/UserManager.java` and accepted by the
`@QuietModeFlag` IntDef):

| Flag | Value | Purpose |
|---|---|---|
| `QUIET_MODE_DISABLE_ONLY_IF_CREDENTIAL_NOT_REQUIRED` | 0x1 | Only resume if no lock screen challenge |
| `QUIET_MODE_DISABLE_DONT_ASK_CREDENTIAL` | 0x2 | Resume without prompting for the profile credential |

#### Profile Removal Cascade

When a parent user is removed, all associated profiles are removed first:

```java
// Source: frameworks/base/services/core/java/com/android/server/pm/UserManagerService.java:7447
private boolean removeUserWithProfilesUnchecked(int userId) {
    // 1. Find all profiles where profileGroupId == userId
    // 2. removeUserUnchecked() for each profile
    // 3. removeUserUnchecked() for the user itself
}
```

Each profile removal triggers:

- `FLAG_DISABLED` set on UserInfo, marked as partial
- `ActivityManager.stopUser()` stops all processes
- `PackageManager.cleanUpUser()` removes per-user package data
- `StorageManager.destroyUserStorage()` wipes CE and DE directories
- `removeUserInfo()` deletes the user metadata
- `ACTION_USER_REMOVED` broadcast

### 31.4.9 Cross-Profile Apps API

Android provides a public API for apps that need to communicate across
profile boundaries. The `CrossProfileApps` system service manages this:

```java
// Source: frameworks/base/core/java/android/content/pm/CrossProfileApps.java
public class CrossProfileApps {
    // Get profiles this app can interact with
    List<UserHandle> getTargetUserProfiles();

    // Check if cross-profile interaction is permitted
    boolean canInteractAcrossProfiles();

    // Launch an activity in the target profile
    void startActivity(Intent intent, UserHandle targetUser);

    // Launch the main activity in the target profile
    void startMainActivity(ComponentName component, UserHandle targetUser);
}
```

#### Cross-Profile Intent Filter Mechanics

The `CrossProfileIntentFilter` class controls which intents can cross profile
boundaries:

```java
// Source: frameworks/base/services/core/java/com/android/server/pm/CrossProfileIntentFilter.java:42
class CrossProfileIntentFilter extends WatchedIntentFilter {
    final int mTargetUserId;        // Which user can receive
    final String mOwnerPackage;     // Package that created the filter
    final int mFlags;               // Behavior flags
    final int mAccessControlLevel;  // Who can modify (@AccessControlLevel)
}
```

Access control levels restrict who can add or modify filters:

| Level | Value | Description |
|---|---|---|
| `ACCESS_LEVEL_ALL` | 0 | Any caller can modify |
| `ACCESS_LEVEL_SYSTEM` | 10 | Only system can modify |
| `ACCESS_LEVEL_SYSTEM_ADD_ONLY` | 20 | System can add but not remove |

The `FLAG_ALLOW_CHAINED_RESOLUTION` flag (value `0x00000010`) enables intent
resolution across three or more linked profiles — for example, personal →
work → clone profile chains.

#### Default Cross-Profile Intents

The system pre-configures several cross-profile intent filters during profile
creation. These allow essential functionality to work across profiles:

- **Web browsing** — `ACTION_VIEW` with `http/https` schemes
- **Phone calls** — `ACTION_DIAL`, `ACTION_CALL_EMERGENCY`, `ACTION_CALL_PRIVILEGED`
- **Settings** — `ACTION_DATA_ROAMING_SETTINGS`, `ACTION_NETWORK_OPERATOR_SETTINGS`
- **Camera capture** — `ACTION_IMAGE_CAPTURE`, `ACTION_VIDEO_CAPTURE`
- **File picking** — `ACTION_GET_CONTENT`, `ACTION_OPEN_DOCUMENT`

Apps in the work profile can open web links in the personal browser. Personal
apps can start phone calls that route through the work dialer. These
cross-profile intent filters govern all of this.

### 31.4.10 Enterprise Policy Integration

The Device Policy Controller (DPC) installed as profile owner can enforce
restrictions that apply only within the work profile:

#### Profile-Scoped Restrictions

```java
// Source: frameworks/base/services/core/java/com/android/server/pm/UserManagerService.java:4383
// (updateUserRestrictionsInternalLR)
// Restrictions are merged from three sources:
// BASE    → mBaseUserRestrictions (per-user defaults)
// DPL     → Device Policy Local (profile-owner restrictions)
// DPG     → Device Policy Global (device-wide restrictions)
// Merged  → mCachedEffectiveUserRestrictions
```

Common profile-owner restrictions include:

| Restriction | Effect |
|---|---|
| `DISALLOW_CAMERA` | Disables camera in work apps |
| `DISALLOW_SHARE_INTO_MANAGED_PROFILE` | Blocks sharing from personal to work |
| `DISALLOW_UNIFIED_PASSWORD` | Requires separate work lock screen |
| `DISALLOW_INSTALL_APPS` | Prevents installing apps in work profile |
| `DISALLOW_BLUETOOTH_SHARING` | Prevents work Bluetooth connections |

#### Credential Sharing

Work profiles support credential sharing with the parent user, controlled by
the `credentialShareableWithParent` property in `UserProperties`:

```java
// Source: frameworks/base/services/core/java/com/android/server/pm/UserTypeFactory.java
.setDefaultUserProperties(new UserProperties.Builder()
        .setCredentialShareableWithParent(true))  // Unified lock screen
```

When credential sharing is enabled, unlocking the device also unlocks the work
profile. When disabled (via `DISALLOW_UNIFIED_PASSWORD`), the work profile
requires its own PIN/password/biometric.

### 31.4.11 Work Profile UI Integration

#### Launcher Work Tab

Work profiles appear in a dedicated **Work** tab in supported launchers. This
is controlled by the `UserProperties.showInLauncher` setting:

```java
// Source: frameworks/base/services/core/java/com/android/server/pm/UserTypeFactory.java
.setShowInLauncher(SHOW_IN_LAUNCHER_SEPARATE)  // Separate "Work" tab
```

The `LauncherApps` system service provides the API for launchers to query and
display work profile apps:

- `getActivityList(packageName, userHandle)` — list launchable activities
- `isPackageEnabled(packageName, userHandle)` — check if a work app is enabled
- `startMainActivity(componentName, userHandle)` — launch a work app

#### SystemUI Integration

SystemUI displays work profile status through several components:

- **Status bar icon** — briefcase icon (`stat_sys_managed_profile_status`)
  when the work profile is active
- **Quick Settings tile** — "Work mode" toggle that controls quiet mode
- **Notification shade** — work notifications grouped with a briefcase badge

```kotlin
// Source: frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/policy/profile/data/repository/impl/ManagedProfileRepositoryImpl.kt
// Monitors managed profile availability and quiet mode state
// Feeds data to the Quick Settings work mode tile
```

#### Contacts Integration

Cross-profile contact lookup is governed by:

```
Settings.Secure.MANAGED_PROFILE_CONTACT_REMOTE_SEARCH
```

When enabled, the personal Contacts app can search work contacts (for caller
ID, for example). But the actual contact data remains in the work profile's
ContactsProvider storage.

---

## 31.5 Private Space

### 31.5.1 Overview

Private Space (introduced in Android 15) provides a hidden, authenticated area for
sensitive apps. Unlike work profiles (which are managed by an enterprise DPC),
Private Space is managed by the user themselves.

```java
// From UserTypeFactory.java
private static UserTypeDetails.Builder getDefaultTypeProfilePrivate() {
    return new UserTypeDetails.Builder()
            .setName(USER_TYPE_PROFILE_PRIVATE)
            .setBaseType(FLAG_PROFILE)
            .setProfileParentRequired(true)
            .setMaxAllowed(android.multiuser.Flags.privateProfilesForAll()
                    ? getMaxSwitchableUsers() : 1)
            .setMaxAllowedPerParent(1)
            .setEnabled(!android.multiuser.Flags.blockPrivateSpaceCreation()
                    || !ActivityManager.isLowRamDeviceStatic() ? 1 : 0)
            // ... badges, labels, restrictions
            .setDefaultRestrictions(getDefaultPrivateProfileRestrictions())
            .setDefaultUserProperties(new UserProperties.Builder()
                    .setStartWithParent(true)
                    .setCredentialShareableWithParent(true)
                    .setAuthAlwaysRequiredToDisableQuietMode(true)
                    .setAllowStoppingUserWithDelayedLocking(true)
                    .setMediaSharedWithParent(false)
                    .setShowInLauncher(UserProperties.SHOW_IN_LAUNCHER_SEPARATE)
                    .setShowInSettings(UserProperties.SHOW_IN_SETTINGS_SEPARATE)
                    .setShowInQuietMode(
                            UserProperties.SHOW_IN_QUIET_MODE_HIDDEN)
                    .setShowInSharingSurfaces(
                            UserProperties.SHOW_IN_SHARING_SURFACES_SEPARATE)
                    .setCrossProfileIntentFilterAccessControl(
                            UserProperties.CROSS_PROFILE_INTENT_FILTER_ACCESS_LEVEL_SYSTEM)
                    .setInheritDevicePolicy(
                            UserProperties.INHERIT_DEVICE_POLICY_FROM_PARENT)
                    .setCrossProfileContentSharingStrategy(
                            UserProperties.CROSS_PROFILE_CONTENT_SHARING_DELEGATE_FROM_PARENT)
                    .setProfileApiVisibility(
                            UserProperties.PROFILE_API_VISIBILITY_HIDDEN)
                    .setItemsRestrictedOnHomeScreen(true)
                    .setUpdateCrossProfileIntentFiltersOnOTA(true));
}
```

The enablement predicate replaced the older `isPrivateProfileEnabled()` helper,
which was removed during the Android 17 development cycle. `UserManager.canAddPrivateProfile()`
(`@TestApi`) was also removed in Android 17 QPR2. Private Space is now
gated by the `android.multiuser.Flags.blockPrivateSpaceCreation()` flag combined
with a low-RAM device check. On a low-RAM device with the block flag set, the
type is disabled. `getDefaultTypeProfilePrivate()` scales the device-wide cap
when `android.multiuser.Flags.privateProfilesForAll()` is enabled, while keeping
`maxAllowedPerParent` at 1. The default restrictions (`getDefaultPrivateProfileRestrictions()`)
add `DISALLOW_BLUETOOTH_SHARING` on top of the common `DISALLOW_WALLPAPER`.

### 31.5.2 Key Differences from Work Profiles

| Feature | Work Profile | Private Space |
|---|---|---|
| Management | Enterprise DPC | User themselves |
| Visibility in quiet mode | Paused (greyed out) | Completely hidden |
| Media sharing | Configurable | Not shared (`mediaSharedWithParent=false`) |
| Profile API visibility | Visible | Hidden (`PROFILE_API_VISIBILITY_HIDDEN`) |
| Authentication to unlock | Optional | Always required (`authAlwaysRequiredToDisableQuietMode=true`) |
| Home screen items | Normal | Restricted (`itemsRestrictedOnHomeScreen=true`) |
| Cross-profile filters | DPC-controlled | System-only |
| Sharing surfaces | Separate | Separate |

### 31.5.3 Auto-Lock Mechanism

Private Space implements auto-locking after device inactivity:

```java
// From UserManagerService.java
private static final long PRIVATE_SPACE_AUTO_LOCK_INACTIVITY_TIMEOUT_MS =
        5 * 60 * 1000;  // 5 minutes

private static final long PRIVATE_SPACE_AUTO_LOCK_INACTIVITY_ALARM_WINDOW_MS =
        TimeUnit.SECONDS.toMillis(55);
```

The auto-lock system works through screen off/on broadcasts:

```mermaid
sequenceDiagram
    participant Screen as Screen Events
    participant UMS as UserManagerService
    participant AM as AlarmManager
    participant PS as Private Space Profile

    Screen->>UMS: ACTION_SCREEN_OFF
    UMS->>AM: Set alarm for 5 minutes
    Note over AM: Timer running...

    alt Screen turns on before timeout
        Screen->>UMS: ACTION_SCREEN_ON
        UMS->>AM: Cancel alarm
    else Timeout expires
        AM->>UMS: Alarm fires
        UMS->>PS: Enable quiet mode (lock)
        Note over PS: All private apps suspended<br/>Private space hidden
    end
```

The preference for auto-lock behavior is stored in Settings:

```java
// From UserManagerService.java
int privateProfileUserId = getPrivateProfileUserId();
// Auto-lock on screen off, after timeout, or never
```

### 31.5.4 Entry Point Hiding

Private Space can hide its entry point from the launcher:

```java
// From UserManagerService.java imports
import static android.content.pm.LauncherUserInfo.PRIVATE_SPACE_ENTRYPOINT_HIDDEN;
import static android.provider.Settings.Secure.HIDE_PRIVATESPACE_ENTRY_POINT;
```

When hidden, the Private Space is not visible in the launcher at all. The user
must use a specific gesture or navigate through Settings to access it.

### 31.5.5 Private Space Biometric Integration

Authentication for Private Space leverages the biometric prompt with custom branding:

```java
// From UserManagerService.java
if (getUserInfo(userId).isPrivateProfile()) {
    // Custom biometric prompt with Private Space branding
    mContext.getString(R.string.private_space_biometric_prompt_title);
}
```

### 31.5.6 PrivateSpace Companion App and Cross-Profile File Transfer

`packages/apps/PrivateSpace/` builds the privileged `PrivateSpace` app
(`com.android.privatespace`, `packages/apps/PrivateSpace/Android.bp:40-53`) that
runs inside the private profile. Its manifest (`AndroidManifest.xml:54-58`)
declares `Manifest.permission.ACCESS_HIDDEN_PROFILES_FULL` so it can access
`PROFILE_API_VISIBILITY_HIDDEN` profile APIs without holding
`RoleManager.ROLE_HOME` (`LauncherAppsService.java:589-595`).

- **Launcher entry and component isolation**: `PrivateSpaceActivity`
  (`PrivateSpaceActivity.kt:48-207`) handles `ACTION_ADD_FILES`
  (`"com.android.privatespace.action.ADD_FILES"`) and `ACTION_OPEN_MARKET_APP`
  (`"com.android.privatespace.action.OPEN_MARKET_APP"`) launcher shortcuts
  (`res/xml/shortcuts.xml:18-36`). On non-private users,
  `PrivateSpaceActivityDisabler.disableActivityIfNotPrivateProfile()`
  (`PrivateSpaceActivityDisabler.kt:27-46`) disables `PrivateSpaceActivity` at
  launch and on `ACTION_BOOT_COMPLETED` (`BootCompletedBroadcastReceiver.kt:36-41`).
- **Pre-transfer validation (`StorageHelper`)**: To import files,
  `PrivateSpaceActivity` opens `Intent.ACTION_OPEN_DOCUMENT` with
  `DocumentsContract.EXTRA_EXCLUDED_USERS` excluding `applicationContext.user`
  (`PrivateSpaceActivity.kt:126-139`). `PrivateSpaceViewModel`
  (`PrivateSpaceViewModel.kt:55-56, 168-173, 210-275`) rejects same-user URIs
  (`uri.userInfo == null`) and caps each transfer at 100 files and 2 GB. It
  calls `StorageHelper` (`StorageHelperImpl`, `StorageHelper.kt:31-81`) to sum
  file sizes and verify free storage minus a 256 MB buffer.
- **Cross-profile `FileTransferService` and `FileTransferManagerImpl`**: Confirmed
  transfers launch `FileTransferService` (`FileTransferService.kt:35-105`), a
  `mediaProcessing` foreground service (`AndroidManifest.xml:40-43`).
  `FileTransferManagerImpl` (`FileTransferManagerImpl.kt:39-148, 226-343`) copies
  selected URIs into `MediaStore.Downloads.EXTERNAL_CONTENT_URI` in the private
  profile and deletes originals via `DocumentsContract.deleteDocument()` when
  moving. After reboot or unlock, `BootCompletedBroadcastReceiver` runs
  `FileTransferStateChecker.postBootTransferStateCheck()`
  (`FileTransferStateChecker.kt:31-40`) to alert on interrupted transfers.

---

## 31.6 Per-User Storage

### 31.6.1 Storage Layout

Android maintains separate storage areas for each user:

```
/data/
    system/users/          # System-level user metadata
        userlist.xml
        0/                 # User 0 metadata
        10/                # User 10 metadata

    user/                  # Per-user CE app data roots
    user/0/                # CE storage for user 0 (/data/data is bind-mounted here)
        com.example.app/   # App data
    user/10/               # CE storage for user 10
        com.example.app/   # Separate app data instance

    user_de/               # Device-encrypted storage
    user_de/0/             # DE storage for user 0
        com.example.app/
    user_de/10/            # DE storage for user 10
        com.example.app/

    misc/                  # Shared misc data
    misc_de/               # Device-encrypted misc
    misc_ce/               # Credential-encrypted misc
```

### 31.6.2 CE vs. DE Storage

Android implements File-Based Encryption (FBE) with two encryption classes:

```mermaid
graph TB
    subgraph "Device Encrypted (DE)"
        DE_DESC["Available immediately after boot<br/>Before user unlocks device"]
        DE_DATA[/data/user_de/userId/]
        DE_USE["Used for: alarm data, phone app,<br/>direct boot aware apps"]
    end

    subgraph "Credential Encrypted (CE)"
        CE_DESC["Available only after user<br/>enters credential/biometric"]
        CE_DATA[/data/user/userId/]
        CE_USE["Used for: all regular app data,<br/>photos, messages, etc."]
    end

    BOOT[Device Boot] --> DE_DESC
    UNLOCK[User Unlock] --> CE_DESC

    style DE_DESC fill:#fff3e0
    style CE_DESC fill:#e3f2fd
```

| Property | CE (Credential Encrypted) | DE (Device Encrypted) |
|---|---|---|
| Path | `/data/user/<userId>/` | `/data/user_de/<userId>/` |
| Available after | User credential entry | Device boot |
| Encryption key | Derived from user credential | Derived from device key |
| Typical data | App data, photos, messages | Alarms, call logs, direct boot data |
| Access API | `Context.getDataDir()` | `Context.createDeviceProtectedStorageContext()` |

### 31.6.3 Storage Preparation

`UserDataPreparer` handles creating storage directories for new users:

```java
// From UserDataPreparer.java
void prepareUserData(UserInfo userInfo, int flags) {
    try (PackageManagerTracedLock installLock = mInstallLock.acquireLock()) {
        final StorageManager storage = mContext.getSystemService(StorageManager.class);
        /*
         * Internal storage must be prepared before adoptable storage,
         * since the user's volume keys are stored in their internal storage.
         */
        prepareUserDataLI(null /* internal storage */, userInfo, flags, true);
        for (VolumeInfo vol : storage.getWritablePrivateVolumes()) {
            final String volumeUuid = vol.getFsUuid();
            if (volumeUuid != null) {
                prepareUserDataLI(volumeUuid, userInfo, flags, true);
            }
        }
    }
}
```

Internal storage is always prepared first because adoptable storage volume keys are
stored in the user's internal storage.

### 31.6.4 Per-User Package Installation

Not all system packages are installed for every user. `UserSystemPackageInstaller`
controls which packages are available per user type:

```java
// From UserSystemPackageInstaller.java
// The per-user-type allowlist/denylist comes from SystemConfig's
// <install-in-user-type> entries in /etc/sysconfig XML, read via
// SystemConfig.getAndClearPackageToUserTypeAllowlist().
// The enforcement mode is the integer resource
// config_userTypePackageWhitelistMode (bit values 1/2/4/8).
```

The installer reads the allowlists and denylists from the device's sysconfig
XML. This makes sure (for example) that enterprise management apps are only
installed in work profiles and consumer apps are not installed in restricted
profiles.

### 31.6.5 External Storage per User

Each user gets their own isolated external storage:

```
/storage/emulated/0/    # User 0's external storage
/storage/emulated/10/   # User 10's external storage
```

The FUSE daemon mediates access, ensuring each user can only see their own files.
The `sdcardfs` or FUSE-based filesystem applies UID-based access controls matching
the user's UID range.

---

## 31.7 User Switching

### 31.7.1 User Switch Overview

User switching transitions the foreground from one full user to another. This is a
complex operation involving `ActivityManagerService`, `WindowManagerService`,
`UserManagerService`, and all system services.

```mermaid
sequenceDiagram
    participant UI as Settings / SystemUI
    participant AM as ActivityManagerService
    participant UMS as UserManagerService
    participant WM as WindowManagerService
    participant PKG as PackageManagerService
    participant APPS as User Apps

    UI->>AM: switchUser(targetUserId)
    AM->>UMS: Check switchability
    UMS-->>AM: SWITCHABILITY_STATUS_OK

    AM->>WM: setSwitchingUser(true)
    AM->>WM: startUserSwitchTransition(oldUserId, newUserId)
    Note over WM: Show user-switching dialog

    AM->>AM: Stop foreground user's activities
    AM->>APPS: Send USER_BACKGROUND broadcast

    AM->>AM: Start target user
    AM->>UMS: onUserStarting(targetUser)

    Note over AM: Wait for target user to be unlocked

    AM->>APPS: Send USER_FOREGROUND broadcast
    AM->>APPS: Send USER_SWITCHED broadcast
    AM->>WM: setSwitchingUser(false)
    Note over WM: Dismiss dialog, show new user's desktop
```

### 31.7.2 Switchability Checks

Before switching, the system verifies the switch is allowed:

```java
// From UserManagerService.java
public @UserManager.UserSwitchabilityResult int getUserSwitchability(
        @UserIdInt int userId) {
    int flags = UserManager.SWITCHABILITY_STATUS_OK;

    // Check 1: User in phone call?
    if (telecomManager != null && telecomManager.isInCall()) {
        flags |= UserManager.SWITCHABILITY_STATUS_USER_IN_CALL;
    }

    // Check 2: User switch disallowed by policy?
    if (mLocalService.hasUserRestriction(DISALLOW_USER_SWITCH, userId)) {
        flags |= UserManager.SWITCHABILITY_STATUS_USER_SWITCH_DISALLOWED;
    }

    // Check 3: System user locked? (non-HSUM only)
    if (!isHeadlessSystemUserMode()) {
        if (!allowUserSwitchingWhenSystemUserLocked && !systemUserUnlocked) {
            flags |= UserManager.SWITCHABILITY_STATUS_SYSTEM_USER_LOCKED;
        }
    }

    return flags;
}
```

Switchability result flags:

| Flag | Meaning |
|---|---|
| `SWITCHABILITY_STATUS_OK` | Switching allowed |
| `SWITCHABILITY_STATUS_USER_IN_CALL` | Active phone call |
| `SWITCHABILITY_STATUS_USER_SWITCH_DISALLOWED` | DPM restriction active |
| `SWITCHABILITY_STATUS_SYSTEM_USER_LOCKED` | System user not yet unlocked |

### 31.7.3 User Visibility Mediator

`UserVisibilityMediator` determines which users are "visible" -- meaning they
should have their apps running and accessible:

```java
// From UserVisibilityMediator.java (class doc)
// Three modes:
// 1. SUSD (Single User Single Display) - phones, tablets
//    Only current foreground user + profiles are visible
// 2. MUMD (Multiple Users Multiple Displays) - automotive
//    Background users can be visible on secondary displays
// 3. MUPAND (Multiple Passengers, No Driver) - automotive
//    All human users in background, system user in foreground
```

For the standard phone mode (SUSD):

- The foreground user is visible
- All profiles of the foreground user are visible
- All other users are invisible

For automotive (MUMD):

- The foreground user is visible on the main display
- Additional users can be visible on passenger displays
- Each user-display mapping is tracked

```mermaid
graph TB
    subgraph "SUSD Mode (Phones)"
        FG[Foreground User 0] --> V1[Visible]
        WP["Work Profile 11<br/>parent=0"] --> V2[Visible]
        BG[Background User 10] --> INV1[Invisible]
    end

    subgraph "MUMD Mode (Automotive)"
        DRIVER["Driver User 0<br/>Main Display"] --> VD[Visible]
        PASS1["Passenger User 10<br/>Rear Display 1"] --> VP1[Visible]
        PASS2["Passenger User 12<br/>Rear Display 2"] --> VP2[Visible]
    end
```

### 31.7.4 Process Management During Switch

When switching users, the system manages processes carefully:

1. **Transition start:** `WindowManagerService.setSwitchingUser(true)` and
   `startUserSwitchTransition()` put up the user-switching dialog
2. **Background current user:** The current user's activities are paused/stopped
3. **Start target user:** The target user's system services and critical apps start
4. **Unlock if needed:** If the user has a lock screen, wait for unlock
5. **Foreground target user:** Start the user's launcher and restore activities
6. **Transition end:** `setSwitchingUser(false)` dismisses the dialog, showing
   the new user's UI

Profiles of the previous user are stopped. Those whose `UserProperties` set
`allowStoppingUserWithDelayedLocking` are stopped with *delayed locking*, so
their CE storage stays unlocked while the profile is stopped. Profiles of the
new user are started (if `startWithParent=true`).

### 31.7.5 Boot User Selection

In Headless System User Mode (HSUM), the system must decide which human user to
foreground after boot:

```java
// From UserManagerService.java
static final int BOOT_STRATEGY_DO_NOT_OVERRIDE = -1;
static final int HSUM_BOOT_STRATEGY_TO_PREVIOUS_FOREGROUND_USER = 0;
static final int HSUM_BOOT_STRATEGY_TO_HSU_FOR_PROVISIONED_DEVICE = 1;

private static final String BOOT_STRATEGY_PROPERTY = "persist.user.hsum_boot_strategy";
```

| Strategy | Value | Behavior |
|---|---|---|
| `BOOT_STRATEGY_DO_NOT_OVERRIDE` | -1 | No override; use the default boot-user selection |
| `HSUM_BOOT_STRATEGY_TO_PREVIOUS_FOREGROUND_USER` | 0 | Boot to the previous foreground (last active) user |
| `HSUM_BOOT_STRATEGY_TO_HSU_FOR_PROVISIONED_DEVICE` | 1 | Boot to the headless system user on provisioned devices |

A `CountDownLatch` waits for the boot user to be determined:

```java
private final CountDownLatch mBootUserLatch = new CountDownLatch(1);
private static final long BOOT_USER_SET_TIMEOUT_MS = 300_000;  // 5 minutes
```

### 31.7.6 User Switcher UI

The user switcher appears in multiple places:

1. **Quick Settings** -- Drop-down user avatar in the notification shade
2. **Lock Screen** -- User selection before unlock
3. **Settings > Users** -- Full user management interface

`SystemUI` reads the user list from `UserManagerService` and presents switching
controls. The `UserSwitcherInteractor` in SystemUI subscribes to user change
broadcasts to keep the UI synchronized (the older `UserSwitcherController` is
a deprecated facade that delegates to it).

#### Home-Screen User Switcher Widget (`packages/apps/Multiuser`)

`packages/apps/Multiuser/` provides a standalone privileged `system_ext` widget
app (`com.android.multiuser`, `packages/apps/Multiuser/Android.bp:17-38`,
`AndroidManifest.xml:20-29`) that places user-switching controls directly on the
home screen or keyguard:

- **`MultiuserWidget` and `MultiuserWidgetReceiver`**: `MultiuserWidget`
  (`MultiuserWidget.kt:57-97`) is a Jetpack Glance `GlanceAppWidget`
  (`SizeMode.Exact`). It reads `UserManager.getAliveUsers()` and switch or
  add-user restrictions via `UsersRepository` (`UsersRepository.kt:31-118`), then
  dispatches `ActivityManager.switchUser()` or SystemUI's switcher dialog
  (`USER_SWITCHER_ACTION`) through `SwitchUserAction` and `UserSwitcherAction`.
  `MultiuserWidgetReceiver` (`MultiuserWidgetReceiver.kt:34-65`,
  `AndroidManifest-Widget.xml:21-39`) refreshes instances on `APPWIDGET_UPDATE`,
  `USER_ADDED`, `USER_REMOVED`, `USER_INFO_CHANGED_BACKGROUND`, and
  `LOCALE_CHANGED`, and schedules `SettingsGlobalJob` (`SettingsGlobalJob.kt:34-83`)
  to watch `ADD_USERS_WHEN_LOCKED`, `USER_SWITCHER_ENABLED`, and `FONT_SCALE`.
- **`Stacks` layout engine (`MultiuserStacksLib`)**: `MultiuserWidgetLib` links
  `MultiuserStacksLib` (`packages/apps/Multiuser/Stacks/Android.bp:6-24`). Its
  `Stack` and `Measurable` primitives (`Stack.kt:32-197`, `Measurable.kt:26-109`)
  let `LayoutViewModel` (`LayoutViewModel.kt:27-74`) evaluate candidate
  arrangements from `LayoutStacks` (`LayoutStacks.kt:28-120`) and run
  `autoLayout(width, height)` to fit arbitrary widget bounds.

### 31.7.7 Broadcasts During User Lifecycle

```mermaid
graph LR
    subgraph "User Start"
        A1["ACTION_USER_STARTING<br/>System only"]
        A2["ACTION_LOCKED_BOOT_COMPLETED<br/>Direct boot apps"]
        A3["ACTION_USER_UNLOCKED<br/>Registered receivers only"]
        A4["ACTION_BOOT_COMPLETED<br/>All apps"]
    end

    subgraph "User Switch"
        B1["ACTION_USER_BACKGROUND<br/>Old user going background"]
        B2["ACTION_USER_FOREGROUND<br/>New user coming foreground"]
        B3["ACTION_USER_SWITCHED<br/>System only"]
    end

    subgraph "User Stop"
        C1["ACTION_USER_STOPPING<br/>System only"]
        C2["ACTION_USER_STOPPED<br/>System only"]
    end

    subgraph "User Removal"
        D1["ACTION_USER_REMOVED<br/>All users"]
    end

    A1 --> A2 --> A3 --> A4
    B1 --> B2 --> B3
    C1 --> C2
```

| Broadcast | Receiver | Timing |
|---|---|---|
| `ACTION_USER_STARTING` | System services | User process beginning to start |
| `ACTION_LOCKED_BOOT_COMPLETED` | Direct-boot aware apps | DE storage available |
| `ACTION_USER_UNLOCKED` | Any app's *registered* receivers (not manifest receivers) | CE storage available |
| `ACTION_BOOT_COMPLETED` | All apps in user | Full storage available |
| `ACTION_USER_BACKGROUND` | System services | User moving to background |
| `ACTION_USER_FOREGROUND` | System services | User moving to foreground |
| `ACTION_USER_SWITCHED` | System services | User switch complete |
| `ACTION_USER_STOPPING` | System services | User being stopped |
| `ACTION_USER_STOPPED` | System services | User fully stopped |
| `ACTION_USER_REMOVED` | All users | User deleted from device |

---

## 31.8 Deep Dive into Internal Mechanisms

### 31.8.1 UserInfo Flags

The `UserInfo.flags` field is a bitmask encoding the user's properties. These flags
are defined in `UserInfo.java`:

```java
// Base type flags (mutually exclusive categories)
public static final int FLAG_PRIMARY   = 0x00000001;
public static final int FLAG_ADMIN     = 0x00000002;
public static final int FLAG_GUEST     = 0x00000004;
public static final int FLAG_RESTRICTED = 0x00000008;

// State flags
public static final int FLAG_INITIALIZED = 0x00000010;
public static final int FLAG_MANAGED_PROFILE = 0x00000020;
public static final int FLAG_DISABLED   = 0x00000040;
public static final int FLAG_QUIET_MODE = 0x00000080;

// Type flags
public static final int FLAG_EPHEMERAL = 0x00000100;
public static final int FLAG_DEMO      = 0x00000200;
public static final int FLAG_FULL      = 0x00000400;
public static final int FLAG_SYSTEM    = 0x00000800;
public static final int FLAG_PROFILE   = 0x00001000;
public static final int FLAG_EPHEMERAL_ON_CREATE = 0x00002000;
public static final int FLAG_MAIN      = 0x00004000;
public static final int FLAG_FOR_TESTING = 0x00008000;

// Convenience checks — some test flag bits, others resolve the userType string
public boolean isAdmin()   { return (flags & FLAG_ADMIN) == FLAG_ADMIN; }
public boolean isProfile() { return (flags & FLAG_PROFILE) != 0; }
public boolean isFull()    { return (flags & FLAG_FULL) != 0; }
public boolean isGuest()   { return UserManager.isUserTypeGuest(userType); }
public boolean isManagedProfile() {
    return UserManager.isUserTypeManagedProfile(userType);
}
public boolean isCommunalProfile() { ... }   // checks userType
public boolean isPrivateProfile()  { ... }   // checks userType
```

`FLAG_EPHEMERAL_ON_CREATE` (`0x00002000`) is distinct from `FLAG_EPHEMERAL`: it
marks a user that was *requested* ephemeral at creation time, even if the user
ends up persistent. Only checks like `isAdmin()`, `isProfile()`, and `isFull()`
are pure bit tests. `isGuest()`, `isManagedProfile()`, `isPrivateProfile()`,
and `isCommunalProfile()` resolve against the stored `userType` string instead.
`isMain()` tests `FLAG_MAIN` via `isMainUnlogged()` after it logs a static
deprecation warning.

Common flag combinations:

| User Type | Flags | Hex |
|---|---|---|
| System user (non-HSUM) | SYSTEM, FULL, PRIMARY, ADMIN, INITIALIZED, MAIN | `0x00004C13` |
| Secondary user | FULL | `0x00000400` |
| Guest (ephemeral) | FULL, GUEST, EPHEMERAL | `0x00000504` |
| Work profile | PROFILE, MANAGED_PROFILE | `0x00001020` |
| Private profile | PROFILE | `0x00001000` |

### 31.8.2 User Restrictions Deep Dive

User restrictions are string-keyed booleans stored in `Bundle` objects. The complete
set of restrictions is defined in `UserManager`:

**Communication Restrictions:**

| Restriction | Effect |
|---|---|
| `DISALLOW_OUTGOING_CALLS` | Block outgoing phone calls |
| `DISALLOW_SMS` | Block sending SMS messages |
| `DISALLOW_OUTGOING_BEAM` | Block NFC beam sharing |

**App Management Restrictions:**

| Restriction | Effect |
|---|---|
| `DISALLOW_INSTALL_APPS` | Cannot install any apps |
| `DISALLOW_INSTALL_UNKNOWN_SOURCES` | Cannot sideload apps |
| `DISALLOW_UNINSTALL_APPS` | Cannot uninstall apps |

**Configuration Restrictions:**

| Restriction | Effect |
|---|---|
| `DISALLOW_CONFIG_WIFI` | Cannot configure WiFi |
| `DISALLOW_CONFIG_WIFI_SHARED` | Cannot configure shared WiFi |
| `DISALLOW_CONFIG_BLUETOOTH` | Cannot configure Bluetooth |
| `DISALLOW_CONFIG_LOCATION` | Cannot change location settings |
| `DISALLOW_CONFIG_TETHERING` | Cannot configure tethering |
| `DISALLOW_CONFIG_VPN` | Cannot configure VPN |

**Security Restrictions:**

| Restriction | Effect |
|---|---|
| `DISALLOW_DEBUGGING_FEATURES` | No USB debugging |
| `DISALLOW_FACTORY_RESET` | Cannot factory reset |
| `DISALLOW_ADD_USER` | Cannot add users |
| `DISALLOW_REMOVE_USER` | Cannot remove users |
| `DISALLOW_USER_SWITCH` | Cannot switch users |

The restriction enforcement is distributed -- each system service checks relevant
restrictions for the calling user. For example, Telecom
(`com.android.server.telecom.UserUtil`) checks `DISALLOW_OUTGOING_CALLS` before
allowing a call.

### 31.8.3 UserSystemPackageInstaller Details

The system package installer determines which pre-installed packages are available
for each user type. It uses allowlists and blocklists from device overlays:

```mermaid
graph TB
    subgraph "Package Installation Decision"
        PKG[System Package]
        TYPE[User Type]

        PKG --> CHECK{"In allowlist<br/>for this type?"}
        TYPE --> CHECK

        CHECK -->|Yes| INSTALL[Install for user]
        CHECK -->|No| SKIP[Skip installation]

        CHECK -->|In blocklist| SKIP
        CHECK -->|No list entry| DEFAULT{"Default behavior<br/>install or skip"}
    end
```

OEMs configure per-type allowlists in SystemConfig XML (under `/etc/sysconfig`):

- `<install-in-user-type package="...">` entries, with `<install-in user-type="..."/>`
  and `<do-not-install-in user-type="..."/>` children
- The enforcement mode comes from the `config_userTypePackageWhitelistMode`
  integer resource (bit values 1/2/4/8)

This ensures that:

- Enterprise management apps are available in work profiles
- Consumer entertainment apps skip restricted profiles
- System utilities are available everywhere
- Carrier-specific apps match device configuration

### 31.8.4 The UserFilter System

`UserManagerService` uses `UserFilter` for efficiently querying subsets of users:

```java
// From UserFilter.java
// The filter knobs (set through UserFilter.Builder) are:
// - includePartial (withPartialUsers): include users being created/removed
// - includeDying (withDyingUsers): include users in the middle of removal
// - requiredFlags (setRequiredFlags): only users with these UserInfo flags
// - excludedIds (excludeUserId): skip specific user ids
// By default, partial and dying users are excluded.
```

The filter system avoids creating intermediate lists by applying predicates directly
during iteration over the `mUsers` SparseArray.

### 31.8.5 Cross-Profile Intent Filter Mechanics

Cross-profile intent filters are implemented using `DefaultCrossProfileIntentFilter`:

```mermaid
sequenceDiagram
    participant PA as Personal App
    participant AM as ActivityManager
    participant PM as PackageManager
    participant CPIF as CrossProfileIntentFilter
    participant WA as Work App

    PA->>AM: startActivity(intent)
    AM->>PM: resolveActivity(intent, userId=0)
    PM->>CPIF: Check cross-profile filters
    CPIF-->>PM: Filter matches:<br/>Forward to profile 11
    PM-->>AM: Target in profile 11
    AM->>WA: Start activity in profile 11
```

Each `DefaultCrossProfileIntentFilter` specifies:

- An `IntentFilter` pattern to match
- A forwarding `direction` — `TO_PARENT` or `TO_PROFILE`
- Forwarding `flags` such as `SKIP_CURRENT_PROFILE` or `ONLY_IF_NO_MATCH_FOUND`
- `letsPersonalDataIntoProfile`, which is suppressed when
  `DISALLOW_SHARE_INTO_MANAGED_PROFILE` is set

The resolution strategy is controlled by `crossProfileIntentResolutionStrategy`:

- `NO_FILTERING`: All matching intents can cross profiles
- Standard: Only explicitly filtered intents cross

### 31.8.6 User Lifecycle Broadcasts in Detail

When a user starts for the first time after boot (or after being created):

```mermaid
graph TD
    START[User Start Requested] --> B1["ACTION_USER_STARTING<br/>Ordered broadcast<br/>System only"]
    B1 --> DE[DE Storage Unlocked]
    DE --> B2["ACTION_LOCKED_BOOT_COMPLETED<br/>Direct boot apps start"]
    B2 --> CRED[User Enters Credential]
    CRED --> CE[CE Storage Unlocked]
    CE --> B3["ACTION_USER_UNLOCKING<br/>System only"]
    B3 --> B4["ACTION_USER_UNLOCKED<br/>Registered receivers only"]
    B4 --> B5["ACTION_BOOT_COMPLETED<br/>All apps in user"]
```

For user switching:

```mermaid
graph TD
    SWITCH[Switch Requested] --> B1["ACTION_USER_BACKGROUND<br/>Old user: extras.EXTRA_USER_HANDLE"]
    B1 --> STOP[Old user's activities stopped]
    STOP --> B2["ACTION_USER_FOREGROUND<br/>New user: extras.EXTRA_USER_HANDLE"]
    B2 --> B3["ACTION_USER_SWITCHED<br/>System only<br/>extras.EXTRA_USER_HANDLE"]
```

The `EXTRA_USER_HANDLE` in these broadcasts contains the user ID that the event
pertains to. System services register receivers for these broadcasts to
initialize/deinitialize per-user state.

### 31.8.7 Headless System User Mode (HSUM)

In HSUM, user 0 exists but is not a "human" user. It runs system services and
background tasks, while actual human users start as secondary full users:

```mermaid
graph TB
    subgraph "Traditional Mode"
        U0T["User 0<br/>System + Human User<br/>Visible, Interactive"]
        U10T["User 10<br/>Secondary Human"]
    end

    subgraph "Headless System User Mode"
        U0H["User 0<br/>System Only<br/>Background, Not Interactive"]
        U10H["User 10<br/>Main Human User<br/>FLAG_MAIN"]
        U11H["User 11<br/>Secondary Human"]
    end
```

HSUM configuration:

```java
// From UserTypeFactory.java
private static UserTypeDetails.Builder getDefaultTypeSystemHeadless() {
    // ... adds DISALLOW_MODIFY_ACCOUNTS and (under hsuDeniedLocation) DISALLOW_SHARE_LOCATION
    return new UserTypeDetails.Builder()
            .setName(USER_TYPE_SYSTEM_HEADLESS)
            .setBaseType(FLAG_SYSTEM)
            .setDefaultUserInfoPropertyFlags(FLAG_PRIMARY)
            .setMaxAllowed(1)
            .setDefaultRestrictions(restrictions)
            .setDefaultSecureSettings(secureSettings);
}
```

In HSUM:

- The system user does not have `FLAG_FULL`, so it cannot run user-facing activities
- A "main user" with `FLAG_MAIN` serves as the device owner's human identity
- The first switchable user is foregrounded after boot
- The system user stays running but invisible

This mode is primarily used on automotive platforms where the "device" is the car's
infotainment system. The system user manages vehicle-level services, while
individual human users (driver, passengers) have their own profiles.

### 31.8.8 Multi-User on Multiple Displays (MUMD)

On automotive devices with multiple screens, different users can be visible
simultaneously on different displays:

```mermaid
graph TB
    subgraph "Car with Multiple Displays"
        MAIN["Main Display<br/>Driver: User 10"]
        REAR1["Rear Display 1<br/>Passenger: User 12"]
        REAR2["Rear Display 2<br/>Passenger: User 13"]
        CLUSTER["Cluster Display<br/>System Info"]
    end

    UVM[UserVisibilityMediator] --> MAIN
    UVM --> REAR1
    UVM --> REAR2

    style MAIN fill:#e3f2fd
    style REAR1 fill:#e8f5e9
    style REAR2 fill:#fff3e0
```

The `UserVisibilityMediator` tracks user-to-display assignments:

```java
// From UserVisibilityMediator.java
// MUMD mode maintains:
// - mUsersAssignedToDisplayOnStart: SparseIntArray (userId -> displayId)
// - mExtraDisplaysAssignedToUsers: reverse mapping
// - Visibility queries check both foreground user and display assignments
```

MUMD mode extends the visibility concept:

- `isUserVisible(userId)`: True if user is foreground OR assigned to any display
- `isUserVisible(userId, displayId)`: True if user is assigned to that specific display
- `getVisibleUsers()`: Returns all users that are currently visible on any display

### 31.8.9 UserData Persistence Format

The per-user XML file contains the full user state:

```xml
<?xml version="1.0" encoding="utf-8"?>
<user
    id="11"
    serialNumber="14"
    flags="0x00001020"
    type="android.os.usertype.profile.MANAGED"
    created="1700000000000"
    lastLoggedIn="1700100000000"
    lastLoggedInFingerprint="google/pixel8/pixel8:14/..."
    lastEnteredForeground="0"
    profileGroupId="0"
    profileBadge="0">
    <name>Work</name>
    <restrictions>
        <entry key="no_wallpaper" type="b">true</entry>
        <entry key="no_bluetooth_sharing" type="b">true</entry>
    </restrictions>
    <device_policy_local_restrictions />
    <device_policy_global_restrictions />
    <userProperties>
        <!-- Properties serialized from UserProperties -->
    </userProperties>
    <ignorePrepareStorageErrors>false</ignorePrepareStorageErrors>
</user>
```

Restriction value types:

- `"b"` = boolean
- `"s"` = string
- `"i"` = integer
- `"sa"` = string array
- `"B"` = bundle
- `"BA"` = bundle array

### 31.8.10 User Version Migration

The user data format has evolved over Android releases. The current version in
Android 17 QPR2 is 12:

```java
// From UserManagerService.java:362
private static final int USER_VERSION = 12;
```

When the device updates, `UserManagerService.upgradeIfNecessaryLP()` runs
migration logic for each version step. Examples include adding new fields and
converting from the old `FLAG`-based system to `userType` strings. Version 12
also migrates guest `DISALLOW_CONFIG_WIFI` to `DISALLOW_CONFIG_WIFI_SHARED` and
strips `FLAG_ADMIN` from the headless system user (`UserManagerService.java:5690-5721`).

### 31.8.11 Profile Association and Resolution

When system services need to resolve a user to its "effective" user (e.g., for
content access), they use profile group resolution:

```java
// getProfileParentId resolves a profile to its parent
// For user 0 (not a profile): returns 0
// For work profile 11 (parent=0): returns 0
// For private profile 12 (parent=0): returns 0
```

This is critical for services like `ContentProvider` where a profile might need
to access the parent user's content (or vice versa) through cross-profile
content URIs.

### 31.8.12 Guest User Reset

Guest users have special reset behavior. When the guest user exits (switches away):

1. If the guest is ephemeral (`FLAG_EPHEMERAL`), it is marked for removal
2. A new guest is pre-created to replace it
3. When the old guest's processes stop, its data is wiped
4. The next time someone selects "Guest", they get the fresh pre-created guest

```java
// From UserManagerService.java
private static final String ATTR_GUEST_TO_REMOVE = "guestToRemove";
```

The `guestToRemove` attribute marks a guest that should be destroyed after it
stops running. This ensures a clean slate for each guest session while avoiding
the delay of creating a new user during the switch.

### 31.8.13 User Journey Logging

`UserJourneyLogger` tracks the outcome of user management operations for telemetry:

```java
// From UserJourneyLogger.java — journey IDs map onto the
// USER_LIFECYCLE_JOURNEY_REPORTED statsd atom rather than being literal ints.
public static final int USER_JOURNEY_UNKNOWN =
        FrameworkStatsLog.USER_LIFECYCLE_JOURNEY_REPORTED__JOURNEY__UNKNOWN;
public static final int USER_JOURNEY_USER_SWITCH_FG = ...;
public static final int USER_JOURNEY_USER_SWITCH_UI = ...;
public static final int USER_JOURNEY_USER_START = ...;
public static final int USER_JOURNEY_USER_CREATE = ...;
public static final int USER_JOURNEY_USER_STOP = ...;
public static final int USER_JOURNEY_USER_REMOVE = ...;
public static final int USER_JOURNEY_GRANT_ADMIN = ...;
public static final int USER_JOURNEY_REVOKE_ADMIN = ...;
public static final int USER_JOURNEY_USER_LIFECYCLE = ...;
public static final int USER_JOURNEY_PROMOTE_MAIN_USER = ...;
public static final int USER_JOURNEY_DEMOTE_MAIN_USER = ...;
public static final int USER_JOURNEY_USER_LOGOUT = ...;

// Error codes
public static final int ERROR_CODE_INVALID_SESSION_ID = 0;
public static final int ERROR_CODE_UNSPECIFIED = -1;
public static final int ERROR_CODE_INCOMPLETE_OR_TIMEOUT = 2;
public static final int ERROR_CODE_ABORTED = 3;
public static final int ERROR_CODE_NULL_USER_INFO = 4;
public static final int ERROR_CODE_USER_ALREADY_AN_ADMIN = 5;
public static final int ERROR_CODE_USER_IS_NOT_AN_ADMIN = 6;
public static final int ERROR_CODE_INVALID_USER_TYPE = 7;
public static final int ERROR_CODE_USER_IS_LAST_ADMIN = 8;
```

Each journey constant is an alias for a `FrameworkStatsLog` atom enum value.
The statsd atom definition owns the integers. The logger does not hard-code
them. The set covers user switch (foreground and UI-initiated), start,
create, stop, remove, admin grant/revoke, main-user promote/demote, and logout.
These journeys are logged to `FrameworkStatsLog` for device health monitoring and
aggregate analytics.

### 31.8.14 Communal Profile

The communal profile is a relatively new concept designed for shared-device scenarios
where multiple human users need access to common apps and data:

```java
// From UserTypeFactory.java
private static UserTypeDetails.Builder getDefaultTypeProfileCommunal() {
    return new UserTypeDetails.Builder()
            .setName(USER_TYPE_PROFILE_COMMUNAL)
            .setBaseType(FLAG_PROFILE)
            .setMaxAllowed(1)
            .setProfileParentRequired(false)  // Does NOT require a parent
            .setEnabled(UserManager.isCommunalProfileEnabled() ? 1 : 0)
            .setDefaultUserProperties(new UserProperties.Builder()
                    .setStartWithParent(false)
                    .setShowInLauncher(UserProperties.SHOW_IN_LAUNCHER_SEPARATE)
                    .setCredentialShareableWithParent(false)
                    .setAlwaysVisible(true));  // Visible to all users
}
```

Key communal profile characteristics:

- No parent required (unlike work/private profiles)
- `alwaysVisible=true`: Visible regardless of which user is in the foreground
- `credentialShareableWithParent=false`: Has its own independent credentials
- `startWithParent=false`: Lifecycle managed independently
- Maximum one per device

### 31.8.15 Supervising Profile

The supervising profile supports parental supervision scenarios:

```java
// From UserTypeFactory.java
private static UserTypeDetails.Builder getDefaultTypeProfileSupervising() {
    return new UserTypeDetails.Builder()
            .setName(USER_TYPE_PROFILE_SUPERVISING)
            .setBaseType(FLAG_PROFILE)
            .setMaxAllowed(1)
            .setProfileParentRequired(false)
            .setLabels(R.string.profile_label_supervising)
            .setDefaultRestrictions(getDefaultSupervisingProfileRestrictions())
            .setDefaultSecureSettings(getDefaultNonManagedProfileSecureSettings())
            .setDefaultUserProperties(new UserProperties.Builder()
                    .setStartWithParent(false)
                    .setShowInLauncher(UserProperties.SHOW_IN_LAUNCHER_NO)
                    .setShowInSettings(UserProperties.SHOW_IN_SETTINGS_NO)
                    .setShowInQuietMode(UserProperties.SHOW_IN_QUIET_MODE_HIDDEN)
                    .setCredentialShareableWithParent(false)
                    .setAlwaysVisible(true));
}
```

Notable properties:

- Not shown in launcher or Settings (invisible to the supervised user)
- Always visible to the system (for supervision enforcement)
- Carries `DISALLOW_INSTALL_APPS` by default
  (`getDefaultSupervisingProfileRestrictions()`)

In Android 17 the type is registered unconditionally: the
`android.multiuser.allow_supervising_profile` flag that previously gated it was
cleaned up, so `getDefaultTypeProfileSupervising()` no longer calls
`setEnabled(...)`.

### 31.8.16 Multi-User Impact on System Services

Every system service must be user-aware. The common patterns are:

**Per-User State:**
Most services maintain a `SparseArray<ServiceState>` keyed by user ID.

**User Lifecycle Callbacks:**
Services extend `SystemService` and override:
```java
@Override
public void onUserStarting(@NonNull TargetUser user) { ... }

@Override
public void onUserStopping(@NonNull TargetUser user) { ... }

@Override
public void onUserStopped(@NonNull TargetUser user) { ... }

@Override
public void onUserSwitching(@Nullable TargetUser from, @NonNull TargetUser to) { ... }
```

**Binder Identity:**
Services frequently check the calling user:
```java
int callingUserId = UserHandle.getCallingUserId();
```

And may need to run as a specific user:
```java
Context userContext = context.createContextAsUser(UserHandle.of(userId), 0);
```

**Cross-User Permissions:**
System-level code checks `INTERACT_ACROSS_USERS` or `INTERACT_ACROSS_USERS_FULL`
before accessing another user's data.

### 31.8.17 Maximum User Limits

Maximum user counts are device-configurable. The device-wide cap on switchable
users comes from `UserManager.getMaxSwitchableUsers()`:

```java
// Source: frameworks/base/core/java/android/os/UserManager.java
public static int getMaxSwitchableUsers() {
    return Math.max(1, SystemProperties.getInt("fw.max_users",
            Resources.getSystem().getInteger(R.integer.config_multiuserMaximumUsers)));
}
```

`UserTypeFactory` derives the per-type default cap from this, capping at one
fewer than the switchable budget:

```java
// Source: frameworks/base/services/core/java/com/android/server/pm/UserTypeFactory.java
private static int getDefaultMaxAllowedForSwitchableTypes() {
    return getMaxSwitchableUsers() - 1;
}
```

OEMs set the budget via:

- `config_multiuserMaximumUsers` resource overlay (typical: 4-8)
- `fw.max_users` system property (for testing)

Per-type limits are also enforced. For example, only 1 guest, only 1 private
profile per parent, and only 1 work profile per parent are allowed. The work
profile limit applies to production builds, through `getMaxManagedProfiles()`.
That method returns 1 unless the build is debuggable.

### 31.8.18 User Switcher Controller in SystemUI

SystemUI implements the user switcher through `UserSwitcherInteractor` (in
`packages/SystemUI/src/com/android/systemui/user/domain/interactor/`); the
older `UserSwitcherController` remains only as a deprecated facade that
delegates to it:

```mermaid
graph TB
    subgraph "SystemUI User Switcher"
        USC[UserSwitcherInteractor]
        USC --> USERS["User Records<br/>from UserManager"]
        USC --> QS[Quick Settings Tile]
        USC --> LS[Lock Screen Selector]
        USC --> DIALOG[Full-Screen Dialog]
    end

    UMS[UserManagerService] -->|"getUsers()"| USC
    AM[ActivityManager] -->|"switchUser()"| SWITCH[User Switch]
    USC --> AM
```

The interactor's broadcast receiver listens for:

- `ACTION_USER_ADDED` / `ACTION_USER_REMOVED`: Update user list
- `ACTION_USER_SWITCHED`: Update current user indicator
- `ACTION_USER_INFO_CHANGED`: Update user names/avatars

### 31.8.19 Security Model Summary

```mermaid
graph TB
    subgraph "User A (UID range 0-99999)"
        APP_A1[App1: UID 10045]
        APP_A2[App2: UID 10128]
        DATA_A[/data/user/0/]
    end

    subgraph "User B (UID range 1000000-1099999)"
        APP_B1[App1: UID 1010045]
        APP_B2[App2: UID 1010128]
        DATA_B[/data/user/10/]
    end

    APP_A1 -.->|"Cannot access"| DATA_B
    APP_B1 -.->|"Cannot access"| DATA_A

    KERNEL["Linux Kernel<br/>UID-based access control"] --> APP_A1
    KERNEL --> APP_A2
    KERNEL --> APP_B1
    KERNEL --> APP_B2

    style KERNEL fill:#fff3e0
```

Isolation guarantees:

1. **Process isolation:** Each user's apps run with different UIDs
2. **File isolation:** Each user has separate `/data/user/<id>/` directories
3. **Encryption isolation:** Each user has separate CE/DE encryption keys
4. **Network isolation:** Network policies can be applied per-user
5. **Keystore isolation:** Each user has an independent keystore
6. **Account isolation:** AccountManager maintains per-user account lists
7. **Settings isolation:** Most Settings.Secure values are per-user
8. **Notification isolation:** Notifications are per-user
9. **Clipboard isolation:** Clipboard contents are per-user (with cross-profile exceptions)

### 31.8.20 Multi-User Impact on Content Providers

Content providers must handle multi-user access carefully:

```mermaid
graph TB
    subgraph "User 0 Process"
        APP0[App in User 0]
        CP0["ContentProvider<br/>authority: contacts<br/>User 0 instance"]
    end

    subgraph "User 10 Process"
        APP10[App in User 10]
        CP10["ContentProvider<br/>authority: contacts<br/>User 10 instance"]
    end

    APP0 --> CP0
    APP10 --> CP10
    APP0 -.->|"Cannot directly access"| CP10

    subgraph "Cross-Profile Access"
        CPCP["CrossProfileContentProvider<br/>Requires INTERACT_ACROSS_USERS"]
    end

    APP0 -->|"Special URI scheme"| CPCP --> CP10
```

Each content provider runs as a separate instance per user. The `content://` URI
scheme does not inherently carry user identity -- the system resolves the provider
instance based on the calling process's user ID.

For cross-profile access (e.g., work contacts appearing in personal dialer):

- The provider must be configured for cross-profile access
- The calling app needs `INTERACT_ACROSS_USERS` or similar permission
- Special URI schemes (e.g., `content://com.android.contacts/enterprise/...`)
  are used for cross-profile contact resolution

### 31.8.21 Per-User Settings

`Settings.Secure` values are stored per-user, while `Settings.Global` values are
device-wide:

```
/data/system/users/0/settings_secure.xml    # User 0 secure settings
/data/system/users/10/settings_secure.xml   # User 10 secure settings
/data/system/users/0/settings_system.xml    # User 0 system settings
/data/system/users/0/settings_global.xml    # Global settings (stored under the system user)
```

When code calls `Settings.Secure.getString()`, the system automatically resolves
to the calling user's settings database. To access another user's settings:

```java
Settings.Secure.getStringForUser(contentResolver, key, userId);
```

### 31.8.22 Multi-User Notification Handling

Notifications are user-scoped. `NotificationManagerService` maintains separate
notification lists per user:

- Each user's apps can only see/dismiss their own notifications
- When switching users, the notification shade refreshes to show the new user's
  notifications
- Profile notifications (work profile) appear in the parent user's shade with a
  badge indicator
- Private Space notifications are hidden when the space is locked

### 31.8.23 Multi-User and Device Administration

Device Policy Controller (DPC) interaction with multi-user:

```mermaid
graph TB
    subgraph "Device Owner"
        DO["Device Owner DPC<br/>Controls entire device<br/>Runs in user 0 or main user"]
    end

    subgraph "Profile Owner"
        PO["Profile Owner DPC<br/>Controls work profile only<br/>Runs in profile user 11"]
    end

    DO --> DEVICE_POLICY["Device-wide policies<br/>WiFi config, VPN, etc."]
    PO --> PROFILE_POLICY["Profile-specific policies<br/>App restrictions, password, etc."]

    DO -->|Can create| WP[Work Profile]
    PO -->|Manages| WP
```

Device policies can be:

- **Device-wide:** Applied by device owner, affects all users
- **Profile-specific:** Applied by profile owner, affects only that profile
- **Inherited:** Some profiles inherit policies from parent (controlled by
  `inheritDevicePolicy` property)

### 31.8.24 Multi-User and App Permissions

Each user has an independent set of runtime permissions:

```
User 0: Camera permission granted to com.example.app
User 10: Camera permission NOT granted to com.example.app
```

Permission grants are stored per-user by `PackageManagerService`. When an app
requests a permission at runtime, the dialog and grant/deny state are specific
to the current user.

The `FLAG_PERMISSION_GRANTED_BY_DEFAULT` and `FLAG_PERMISSION_GRANTED_BY_ROLE`
flags also operate per-user, ensuring that role-based permissions reflect each
user's configuration.

### 31.8.25 Multi-User and the Installer

When a user creates a new user (or profile), `PackageManagerService` must decide
which packages to install. The process is:

1. **Enumerate system packages:** All packages in `/system/app/` and
   `/system/priv-app/` are candidates
2. **Apply user type allowlist:** Check `UserSystemPackageInstaller` for type-specific
   inclusions/exclusions
3. **Install selected packages:** Create per-user package data directories
4. **Skip user-installed packages:** Only system packages are auto-installed; user-
   installed apps from other users are not copied

For profiles, additional filtering occurs:

- Work profiles get enterprise-related system apps
- Clone profiles inherit a subset of the parent's installed apps
- Private profiles get the full system package set

### 31.8.26 Multi-User and Process Management

`ActivityManagerService` manages process lifecycle with user awareness:

```mermaid
graph TB
    subgraph "Foreground User (Priority: High)"
        FG_PROC[Foreground app processes]
        FG_SVC[Visible services]
        FG_BG[Background processes]
    end

    subgraph "Background User (Priority: Lower)"
        BG_PROC[Cached processes]
        BG_SVC[Background services]
    end

    subgraph "Profile (Same priority as parent)"
        PROF_PROC[Profile app processes]
        PROF_SVC[Profile services]
    end

    LMKD[Low Memory Killer] -->|"Kill background user first"| BG_PROC
    LMKD -->|"Then foreground user's cached"| FG_BG
```

Process priority considerations:

- Foreground user's processes get highest OOM adjustment priority
- Background user's processes are deprioritized (higher OOM score)
- Profile processes share priority with their parent user
- When memory is low, background user processes are killed first
- On user switch, background users may be stopped, governed by
  `config_multiuserMaxRunningUsers` and `config_multiuserDelayUserDataLocking`

### 31.8.27 Multi-User Boot Sequence

```mermaid
sequenceDiagram
    participant INIT as init / zygote
    participant SS as SystemServer
    participant UMS as UserManagerService
    participant AM as ActivityManagerService
    participant APPS as User 0 Apps

    INIT->>SS: Start system_server
    SS->>UMS: Initialize (read userlist.xml)
    SS->>AM: systemReady()

    Note over AM: Start user 0 (system user)
    AM->>UMS: User 0 starting

    Note over AM: Unlock DE storage
    AM->>APPS: ACTION_LOCKED_BOOT_COMPLETED (user 0)

    Note over AM: User enters credential
    Note over AM: Unlock CE storage
    AM->>APPS: ACTION_BOOT_COMPLETED (user 0)

    Note over AM: Start profiles of user 0
    loop For each profile with startWithParent=true
        AM->>UMS: Start profile
        AM->>APPS: Lifecycle broadcasts for profile
    end

    alt Headless System User Mode
        Note over AM: Start main human user (user 10)
        AM->>AM: switchUser(10)
    end
```

### 31.8.28 Multi-User and Keystore

Android Keystore maintains separate key namespaces per user:

- Each user has an independent keystore daemon namespace
- Keys generated by User 0's apps are inaccessible to User 10's apps
- CE-bound keys are only available when the user's CE storage is unlocked
- Work profile keys are separate from personal keys even though they
  share the same device

This isolation is critical for:

- Separate biometric enrollment per user
- Independent credential storage (passwords, certificates)
- Work profile certificate management by the DPC
- Private Space key isolation

### 31.8.29 Multi-User Testing Strategies

Testing multi-user scenarios requires specific approaches:

**Instrumented Tests:**
```java
@Test
public void testCrossProfileAccess() {
    // Create a managed profile
    UserInfo profile = userManager.createProfileForUser(
            "Test Work", USER_TYPE_PROFILE_MANAGED, 0, 0);

    // Install test app in profile
    // Verify data isolation
    // Verify cross-profile intent filters

    // Clean up
    userManager.removeUser(profile.id);
}
```

**CTS Tests:**
The `android.multiuser.cts` package (test APK `CtsMultiUserTestCases`) contains
comprehensive tests:

- `UserVisibilityTest` -- Tests for all visibility modes
- `UserManagerTest` -- Core user management operations

Cross-profile communication is covered separately by the host-side devicepolicy
suite (`com.android.cts.managedprofile.CrossProfileTest`).

**Manual Testing:**
```bash
# Create test users and profiles quickly
adb shell pm create-user "Test1" && \
adb shell pm create-user --profileOf 0 --managed "Work"

# Run a test scenario
adb shell am instrument -w -e class \
    android.multiuser.cts.UserManagerTest \
    android.multiuser.cts/androidx.test.runner.AndroidJUnitRunner

# Clean up
adb shell pm list users | grep -o "UserInfo{[0-9]*" | \
    grep -v "UserInfo{0" | grep -o "[0-9]*" | \
    xargs -I {} adb shell pm remove-user {}
```

### 31.8.30 Known Limitations and Edge Cases

1. **Maximum user count:** Limited by `PER_USER_RANGE` (100,000) and
   `MAX_USER_ID`. In practice, limited by storage and memory.

2. **User switch latency:** Switching users takes 2-10 seconds depending
   on device performance, number of apps, and whether the target user
   needs to be started.

3. **Profile count per parent:** Most profile types limit to 1 per parent.
   Work profiles allow 1 in production, more on debug builds.

4. **Cross-profile data leakage:** Despite isolation, some system data
   (e.g., WiFi networks, Bluetooth pairings) is shared across users.
   This is by design for usability but can be a concern in enterprise
   deployments.

5. **Background user resource consumption:** Running multiple users
   simultaneously (e.g., MUMD mode) consumes significant RAM and CPU.
   Background users may be throttled or stopped to preserve resources.

6. **Encryption key management:** Each user's CE key must be escrowed
   securely. If a user forgets their credential, CE data is permanently
   inaccessible (by design for security).

7. **App compatibility:** Not all apps handle multi-user correctly.
   Singleton content providers, global shared preferences, and native
   code with hardcoded paths can cause issues in multi-user environments.

---

## 31.9 Android 17 Multi-User Changes

Android 17 did not redraw the multi-user architecture, but it did harden and
clean up several corners of it. The Headless System User (HSU) became a
first-class managed identity. Private Space and the Supervising profile shed
their development feature flags. Two new user restrictions landed, and the user
type query API was reshaped. This section collects the changes that touch the
classes covered earlier in the chapter, each verified against the Android 17
source.

### 31.9.1 Headless System User App Management

In Headless System User Mode the system user (user 0) is not a human user. On
automotive and other HSUM devices it still runs apps. Android 17 makes those
apps manageable and visible rather than anonymous. `getDefaultTypeSystemHeadless()`
(`UserTypeFactory.java:500-545`) conditionally attaches a badge, an activity
allowlist, and location restrictions to the headless system user type:

```java
// Source: frameworks/base/services/core/java/com/android/server/pm/UserTypeFactory.java:500
private static UserTypeDetails.Builder getDefaultTypeSystemHeadless() {
    final Bundle restrictions = getDefaultSystemUserRestrictions();
    restrictions.putBoolean(UserManager.DISALLOW_MODIFY_ACCOUNTS, true);
    if (android.multiuser.Flags.hsuDeniedLocation()) {
        restrictions.putBoolean(UserManager.DISALLOW_SHARE_LOCATION, true);
    }

    final Bundle secureSettings = new Bundle();
    if (android.multiuser.Flags.hsuDeniedLocation()) {
        secureSettings.putString(Settings.Secure.LOCATION_MODE,
                String.valueOf(Settings.Secure.LOCATION_MODE_OFF));
    }

    final UserTypeDetails.Builder builder = new UserTypeDetails.Builder()
            .setName(USER_TYPE_SYSTEM_HEADLESS)
            .setBaseType(FLAG_SYSTEM)
            .setDefaultUserInfoPropertyFlags(FLAG_PRIMARY)
            .setMaxAllowed(1)
            .setDefaultRestrictions(restrictions)
            .setDefaultSecureSettings(secureSettings);

    if (android.multiuser.Flags.hsuAllowlistActivities()) {
        builder.setActivitiesAllowlist(
                com.android.internal.R.array.hsu_allowlist_activities);
        builder.setActivitiesAllowlistMode(Resources.getSystem().getInteger(
                com.android.internal.R.integer.config_hsuActivitiesAllowlistMode));
    }
    if (android.multiuser.Flags.hsuAppManagement()) {
        builder.setIconBadge(com.android.internal.R.drawable.ic_hsu_icon_badge)
                .setBadgePlain(com.android.internal.R.drawable.ic_hsu_badge)
                .setBadgeNoBackground(
                        com.android.internal.R.drawable.ic_hsu_badge_no_background)
                .setBadgeLabels(com.android.internal.R.string.hsu_label_badge)
                .setBadgeColors(com.android.internal.R.color.transparent)
                .setDarkThemeBadgeColors(com.android.internal.R.color.transparent);
    }
    return builder;
}
```

The earlier `hsuNotAdmin()` gate graduated in Android 17 QPR2, so
`USER_TYPE_SYSTEM_HEADLESS` now sets `FLAG_PRIMARY` without `FLAG_ADMIN`
unconditionally. The `USER_VERSION = 12` upgrade also strips `FLAG_ADMIN` from
existing headless system user records. Three additional behaviors remain gated
under `android.multiuser.Flags`:

- **`hsuAppManagement()`** gives HSU apps a badge so they are visually
  distinguishable in Settings (the badge resources are `ic_hsu_*`). The
  `setActivitiesAllowlist`/`setActivitiesAllowlistMode` fields they configure are
  read back through `getActivitiesAllowlist()`/`getActivitiesAllowlistMode()` on
  `UserTypeDetails`.
- **`hsuAllowlistActivities()`** restricts which activities the headless system
  user may launch, via the `hsu_allowlist_activities` array and
  `config_hsuActivitiesAllowlistMode`.
- **`hsuDeniedLocation()`** adds `DISALLOW_SHARE_LOCATION` and sets
  `Settings.Secure.LOCATION_MODE` to `LOCATION_MODE_OFF` on HSU and restricted
  profiles.

HSU notifications also gained dedicated handling on the SystemUI side: the new
`HsuCoordinator` (in
`frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/collection/coordinator/HsuCoordinator.kt`)
filters or allowlists notifications originating from the headless system user.

The HSU baseline restrictions also add `DISALLOW_MODIFY_ACCOUNTS` unconditionally,
so the headless system user cannot add or modify accounts.

#### Headless System User Configuration Options

```mermaid
graph TB
    HSU["USER_TYPE_SYSTEM_HEADLESS<br/>user 0, FLAG_SYSTEM, FLAG_PRIMARY"]

    HSU --> APPMGMT{"hsuAppManagement()"}
    APPMGMT -->|true| BADGE["ic_hsu_* badge<br/>visible in Settings"]

    HSU --> ALLOWACT{"hsuAllowlistActivities()"}
    ALLOWACT -->|true| ALLOW["hsu_allowlist_activities<br/>+ allowlist mode"]

    HSU --> NOLOC{"hsuDeniedLocation()"}
    NOLOC -->|true| LOC["DISALLOW_SHARE_LOCATION<br/>+ LOCATION_MODE_OFF"]

    style HSU fill:#e3f2fd
    style BADGE fill:#e8f5e9
    style ALLOW fill:#fff3e0
    style LOC fill:#fce4ec
```

### 31.9.2 New User Restrictions

Android 17 adds user restrictions defined in
`frameworks/base/core/java/android/os/UserManager.java`:

| Restriction | String key | Effect |
|---|---|---|
| `DISALLOW_ADD_GUEST` | `no_add_guest` | The user cannot create a guest user |
| `DISALLOW_TASK_CONTINUITY_HANDOFF` | `no_task_continuity_handoff` | Blocks cross-device task continuity (handoff) for the user |
| `DISALLOW_INSTALL_UNKNOWN_SOURCES_INCLUDING_REGISTERED_APP_STORES` | `no_install_unknown_sources_including_registered_app_stores` | Blocks sideloading and installs from registered app stores |

`DISALLOW_ADD_GUEST` complements the existing `DISALLOW_ADD_USER` and
`DISALLOW_ADD_PRIVATE_PROFILE` (`no_add_private_profile`) controls, giving
device policy a way to forbid guest creation specifically. In QPR2,
`DISALLOW_INSTALL_UNKNOWN_SOURCES_INCLUDING_REGISTERED_APP_STORES`
(`UserManager.java:776-777`, gated by `android.permission.flags.Flags.FLAG_REGISTERED_APP_STORE`)
supersedes `DISALLOW_INSTALL_UNKNOWN_SOURCES` by also blocking registered app
stores. All three keys are registered in the `UserManager` restriction
`@StringDef` set and flow through `setUserRestriction()` and
`updateUserRestrictionsInternalLR()`. Also in QPR2, the deprecated
three-argument `UserManager.getUsers(boolean, boolean, boolean)` overload was
removed in favor of `getUsers()`, `getAliveUsers()`, and `getUsers(boolean)`.

### 31.9.3 Private Space and Supervising Profile Flag Cleanup

Two profile types lost their development gates during the Android 17 cycle:

- **Private Space.** The `isPrivateProfileEnabled()` helper on `UserManager` was
  removed (see §31.5.1). The private profile type's `setEnabled(...)` predicate is
  now expressed directly in `getDefaultTypeProfilePrivate()`. It is written using
  `android.multiuser.Flags.blockPrivateSpaceCreation()` together with
  `ActivityManager.isLowRamDeviceStatic()`. The gating therefore lives in the
  user-type factory rather than a standalone API.
- **Supervising profile.** The `android.multiuser.allow_supervising_profile`
  flag was cleaned up, and `getDefaultTypeProfileSupervising()` no longer calls
  `setEnabled(...)` (see §31.8.15). The supervising profile is therefore
  registered unconditionally on Android 17.

These are flag-cleanup changes: features that shipped behind flags in earlier
releases are now baseline, with the dead flags and their helper APIs removed.

### 31.9.4 User Type Query API

`UserManager.isUserTypeEnabled(String)` is deprecated in favor of
`isUserTypeSupported(String)`:

```java
// Source: frameworks/base/core/java/android/os/UserManager.java
public boolean isUserTypeSupported(@NonNull String userType) { ... }

/** @deprecated use {@link #isUserTypeSupported(String)} instead. */
@Deprecated
@FlaggedApi(android.multiuser.Flags.FLAG_QUERY_USER_TYPE_SUPPORTED)
public boolean isUserTypeEnabled(@NonNull String userType) {
    return isUserTypeSupported(userType);
}
```

The rename (gated by `android.multiuser.Flags.queryUserTypeSupported()`) reflects
the real question of callers. They ask whether a device *supports* a user
type, not whether it is transiently "enabled." The deprecated method simply
forwards to the new one.

### 31.9.5 Multi-User Multiple Displays (MUMD) Refinements

The three visibility modes that `UserVisibilityMediator` arbitrates are unchanged
in name and meaning on Android 17 (verified in the mediator's class
documentation):

- **SUSD** (Single User on Single Display) for phones and tablets,
- **MUMD** (Multiple Users on Multiple Displays) for automotive concurrent users,
- **MUPAND** (MUltiple PAssengers, No Driver), the no-driver automotive extension.

The Android 17 work here is on the automotive side rather than the mediator
itself. A build flag (`RELEASE_CAR_SYS_EXP_MUMD_SCALABLE_UI_DRIVER`) advances the
ScalableUI experience for MUMD concurrent-user devices. Also, a number of CTS host
tests were updated to skip driver-only behaviors when they run as a passenger user
on MUMD hardware. The mediator continues to track per-display assignments through
`mExtraDisplaysAssignedToUsers` and answer `isUserVisible(userId, displayId)`
queries exactly as described in §31.8.8.

---

## 31.10 Android 17 QPR2 Multi-User Additions

Android 17 QPR2 (`android-17.0.0_r2`, SDK `37.2`) extends multi-user isolation
and management across SystemUI, lock settings, enterprise logging, Mainline
modules, and AAOS. Several additions ship behind aconfig flags or as initial
scaffolding and are noted as such below.

### 31.10.1 SystemUI HSUM Login Screen (UserSelectionScene)

SystemUI introduces `UserSelectionScene` (`frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/login/ui/composable/UserSelectionScene.kt:59-123`)
for signed-out user selection on Headless System User Mode devices.
`SceneContainerFrameworkModule` (`frameworks/base/packages/SystemUI/src/com/android/systemui/scene/SceneContainerFrameworkModule.kt:66, 134, 145, 176-178`)
registers `Scenes.UserSelection` when
`com.android.systemui.enable_hsum_login_screen_in_sysui`
(`frameworks/base/packages/SystemUI/aconfig/users_and_accounts.aconfig:54`) is
enabled. `SceneContainerStartable.handleUserSwitching()`
(`frameworks/base/packages/SystemUI/src/com/android/systemui/scene/domain/startable/SceneContainerStartable.kt:389-404`)
switches to `Scenes.UserSelection` under the same flag.

In `android-17.0.0_r2`, this Flexiglass scene remains scaffolded.
`UserSelectionScene` renders only a containerized or full-screen background
`Box` (`TODO(b/530817759)`), and `UserSelectionViewModel`
(`frameworks/base/packages/SystemUI/src/com/android/systemui/login/ui/viewmodel/UserSelectionViewModel.kt:30-45`)
exposes only blur state. `SceneContainerStartable` also carries
`TODO(b/530129410)` to restrict scene entry to HSUM devices running user 0.

On the framework side, `UserManager.isHeadlessSystemUserLoginScreen()`
(`frameworks/base/core/java/android/os/UserManager.java:2981-2990`, `@TestApi`
gated by `android.multiuser.Flags.isHsuLoginTestApi()`) reports whether the
headless system user serves as a login screen. It checks
`isHeadlessSystemUserMode()` and reads
`com.android.internal.R.bool.config_hsuAsLoginScreen` (`config.xml:3496`,
`false` by default). `UserManagerServiceShellCommand` exposes this check via
`adb shell cmd user is-headless-system-user-login-screen`
(`UserManagerServiceShellCommand.java:546-554`). For devices shipping the
standalone HSUM login screen today, see `packages/apps/Login` (§31.10.8).

### 31.10.2 CE Storage Locking for Stopped Users

Newly created Android users start with Credential-Encrypted (CE) storage
unlocked. When a caller sets a lockscreen knowledge factor (LSKF) before a
user's first start, that user could otherwise start in `RUNNING_UNLOCKED`
instead of `RUNNING_LOCKED`.

`LockSettingsService` closes this gap with `lockUserIfItsNotRunning()`
(`frameworks/base/services/core/java/com/android/server/locksettings/LockSettingsService.java:3691-3715`),
gated by `android.security.Flags.lockCeStorageWhenUserNotRunning()`
(`frameworks/base/core/java/android/security/flags.aconfig:229-236`):

- When `setLockCredentialInternal()` transitions a user from
  `CREDENTIAL_TYPE_NONE` to a non-empty credential
  (`LockSettingsService.java:3631-3633`), `LockSettingsService` calls
  `lockUserIfItsNotRunning(userId)`.
- `lockUserIfItsNotRunning()` skips `USER_SYSTEM` and any user for which
  `UserManagerInternal.isUserRunning(userId)` returns `true`.
- For stopped secondary users, `lockUserIfItsNotRunning()` calls `lockUser(userId)`
  (`LockSettingsService.java:4008-4032`). That method locks CE storage via
  `StorageManager.lockCeStorage()`, wipes Keystore super keys via `lockKeystore()`,
  resets strong auth flags, and clears cached password metrics.

### 31.10.3 Per-User Enterprise Security and Network Logging

`SecurityLogMonitor` (`frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/SecurityLogMonitor.java`)
moves from a single global batch buffer to per-user buffers when both
`Flags.policyStreamliningSecurityLoggingEnabled()` and
`Flags.multiUserManagementReporting()`
(`frameworks/base/core/java/android/app/admin/flags/flags.aconfig:1071-1076`)
are enabled (`isMultiUserLoggingEnabled()`, `SecurityLogMonitor.java:258-261`).

#### SecurityLogMonitor Per-User Batch Routing

```mermaid
flowchart LR
    LOGD["logd SecurityLog"] --> MERGE["SecurityLogMonitor.mergeBatchLocked()"]
    MERGE --> LOOP["mUserLogStates.valueAt(i)"]
    LOOP --> REDACT["SecurityLog.redactEvents()<br/>per UserLogState policy"]
    REDACT --> COPY["copyAndAssignIds()<br/>per-user mNextId"]
    COPY --> BUF["Per-user mPendingLogs<br/>retrieved by userId"]
    MERGE -.->|"if mAuditLogEnabled"| AUDIT["Global mAuditLogEventBuffer"]
```

Each entry in `mUserLogStates` (`SparseArray<UserLogState>`,
`SecurityLogMonitor.java:123-164`) stores `mDeviceWideSecurityLoggingEnabled`,
`mUserSpecificSecurityLoggingEnabled`, an isolated `mPendingLogs` queue, and an
independent `mNextId` sequence. In `DevicePolicyManagerService`
(`frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyManagerService.java`),
`enforceUserSecurityLoggingPolicy()` and `enforceDeviceSecurityLoggingPolicy()`
(`:16386-16405`) route `Reporting.USER_SECURITY_LOGGING` and
`Reporting.DEVICE_SECURITY_LOGGING` through `setSecurityLoggingParams()`
(`:16342-16375`) into `SecurityLogMonitor.setLoggingParams(userId, deviceWide, ...)`
(`SecurityLogMonitor.java:324-367`). During `mergeBatchLocked()`
(`:673-697`), `SecurityLogMonitor` redacts and copies events per active
`UserLogState`, and `retrieveLogs(int userId)` (`:538-564`) enforces per-user
rate limits.

`NetworkLogger` (`frameworks/base/services/devicepolicy/java/com/android/server/devicepolicy/NetworkLogger.java:62-66, 88, 137-180`)
applies the same `multi_user_management_reporting` flag. It replaces its single
handler with `SparseArray<NetworkLoggingHandler> mNetworkLoggingHandlers` keyed
by `userId` (or `UserHandle.USER_ALL` for device-wide logging).

### 31.10.4 Health Connect Per-User Injector Lifecycle

Previously, `HealthConnectInjector` maintained a single static instance
(`sHealthConnectInjector`), forcing `HealthConnectManagerService` to shut down
thread pools, clear caches, and tear down `TransactionManager` on every user
switch. Behind the beta flag `com.android.healthfitness.beta.Flags.multiUserSupport()`
(`packages/modules/HealthFitness/flags/healthfitness-mainline-beta-flags.aconfig:86-91`),
`HealthConnectInjector` now isolates state per user:

- `HealthConnectInjector` (`packages/modules/HealthFitness/service/java/com/android/server/healthconnect/injector/HealthConnectInjector.java:122-123, 564-613`)
  stores per-user injectors in `ConcurrentHashMap<UserHandle, HealthConnectInjector> sInjectors`.
  `getOrCreateInstanceForUser(Context)` looks up or constructs an injector bound
  to `userContext.getUser()`.
- On `onUserSwitching()`, `HealthConnectManagerService`
  (`packages/modules/HealthFitness/service/java/com/android/server/healthconnect/HealthConnectManagerService.java:119-140`)
  cancels scheduled jobs and clears the step tracker on the outgoing user's
  injector without shutting down its thread pools or database.
- On `onUserStopped()`, `HealthConnectManagerService`
  (`HealthConnectManagerService.java:195-204`) calls
  `HealthConnectInjector.removeInstanceForUser()`, shuts down that user's
  thread pools and `TransactionManager`, and stops migration state.
- `isUserSupported()` (`HealthConnectManagerService.java:208-212`) continues to
  exclude profiles (`!userManager.isProfile()`).

### 31.10.5 DeviceLock Offline Secondary-User Kiosk Provisioning

`DeviceLock` enables offline kiosk provisioning for secondary users when the
kiosk APK is already preinstalled for another user on the device. In
`ProvisionHelperImpl`
(`packages/modules/DeviceLock/DeviceLockController/src/com/android/devicelockcontroller/policy/ProvisionHelperImpl.java:207-218, 515-578`):

1. `createInstallKioskAppCallback()` checks `canUsePreinstalledKiosk(isTrustedKioskInstalled)`
   before falling back to Play Store installation. Production builds allow
   preinstalled kiosks only after prior online provisioning marks a trusted
   kiosk (`isTrustedKioskInstalled`) to prevent package squatting. Debuggable
   builds allow them by default (`isDebuggingPreinstalledKioskAllowed()`).
2. `canEnsurePackageInstalledForCurrentUser(packageName)` checks whether the
   package exists for the current user, then queries
   `PackageManager.getPackageInfo(packageName, PackageManager.MATCH_ANY_USER)`
   (`:558-567`).
3. If another user already holds the APK, `installExistingPackageForUser()`
   (`:569-578`) calls
   `PackageInstaller.installExistingPackage(packageName, INSTALL_REASON_UNKNOWN, null)`
   so secondary users complete Setup Wizard provisioning without internet access.

### 31.10.6 PCC Multi-User Content Protection Consent and Egress Reminders

`PccSandboxManagerService` (`frameworks/base/services/core/java/com/android/server/privatecompute/PccSandboxManagerService.java:86-104`)
routes multi-user lifecycle callbacks to two helpers. `onUserUnlocking()`
(`:86-90`) forwards to `mEgressValidationHelper.onUserUnlocking()`. When
`Flags.enablePccAuditabilityUpdates()` is enabled, `onUserStopped()` (`:93-97`)
and `onUserUnlocked()` (`:100-104`) forward to `PccSandboxManagerServiceImpl`
(`frameworks/base/services/core/java/com/android/server/privatecompute/PccSandboxManagerServiceImpl.java:347-359, 2298-2306`).
Two multi-user controls enforce per-user consent and notifications:

- **Per-user Content Protection consent:** Before `ContentProtectionHandler`
  (`frameworks/base/services/core/java/com/android/server/privatecompute/ContentProtectionHandler.java:130-166`) fetches
  `ContentProtectionModel` from `OnDeviceIntelligenceManager`,
  `hasUserConsentForCurrentAssistant(userId)` queries
  `RoleManager.getRoleHoldersAsUser(RoleManager.ROLE_ASSISTANT, UserHandle.of(userId))`.
  It then calls `PccSandboxManagerServiceImpl.hasUserConsent(userId, assistantPackage)`
  (`PccSandboxManagerServiceImpl.java:1780-1798`), which clears calling identity
  and builds a user-scoped context (`createContextAsUser(UserHandle.of(userId), 0)`)
  to check `UnderstanderSettings.isUnderstanderEnabled()`.
- **Per-user 180-day egress reminders:** `EgressReminderHandler`
  (`frameworks/base/services/core/java/com/android/server/privatecompute/EgressReminderHandler.java:153, 220-255, 442-447`) and
  `PccEgressPeriodicService` (`frameworks/base/services/core/java/com/android/server/privatecompute/PccEgressPeriodicService.java:30-54`)
  evaluate reminders across `UserManager.getUserHandles(true)`. The handler
  resolves per-user `PersonalContextManager` instances via `createContextAsUser()`
  and prunes database state when `ACTION_USER_REMOVED` fires or a user becomes
  inactive.

### 31.10.7 AAOS Slim Profiles Cross-Reference

Android 17 QPR2 adds **Slim Profiles** in AAOS for multi-user multi-display
(MUMD) passenger zones, gated by `android.car.feature.manage_slim_profile`
and `android.multiuser.Flags.addUserPropertyAcceptSharedTokens()`. On the
framework side, `UserProperties` adds the `acceptSharedTokens` property
(`frameworks/base/core/java/android/content/pm/UserProperties.java:81, 130, 1430`).
`CarUserService` creates non-ephemeral guest users with that property,
auto-provisions and auto-starts mapped passenger zones at boot, and syncs
driver app uninstallations via `CarPackageManagerService`. See Chapter 62
(Device Form Factors, Section 62.1.4) for the full AAOS implementation.

### 31.10.8 Standalone HSUM Login App (packages/apps/Login)

Alongside the scaffolded SystemUI `UserSelectionScene` (§31.10.1), AOSP adds a
standalone `Login` application under `packages/apps/Login/`
(`packages/apps/Login/README.md:1-18`). It presents a login screen on HSUM
devices that have completed Setup Wizard so people can select an OS user and
authenticate.

- **System-ext installation and manifest routing**: `Android.bp` builds `Login`
  for `system_ext`, and
  `target/product/sysconfig/preinstalled-packages-platform-hsu-as-login.xml`
  pre-installs it for the `SYSTEM` user type (`README.md:11-17`).
  `packages/apps/Login/app/src/main/AndroidManifest.xml:20-53` sets
  `android:directBootAware="true"` and `android:defaultToDeviceProtectedStorage="true"`,
  and registers `LoginLauncherActivity` as `LAUNCHER_APP` (priority `100`) and
  `HOME` (priority `4`).
- **Privileged permissions**: `packages/apps/Login/app/src/main/com.android.login.xml:1-10`
  allowlists `MANAGE_USERS`, `RECEIVE_BOOT_COMPLETED`,
  `WRITE_SECURE_SETTINGS`, `INTERACT_ACROSS_USERS_FULL`, and
  `REPORT_UI_LATENCY_STATS`. The manifest (`AndroidManifest.xml:64-67`) also
  requests `LAUNCH_ACCESSIBILITY_SHORTCUT_CHOOSER_DIALOG` and guards
  `REPORT_UI_LATENCY_STATS` behind `ui_latency_stats_service`.
- **User-0 self-isolation**: `LoginLauncherActivity`
  (`packages/apps/Login/app/src/main/java/com/android/login/LoginLauncherActivity.kt:49-97`)
  uses Hilt + Jetpack Compose (`LoginContent()`). If launched under any user
  other than `UserHandle.USER_SYSTEM`, `onCreate()` disables the component with
  `COMPONENT_ENABLED_STATE_DISABLED` and finishes (`LoginLauncherActivity.kt:74-83`).
- **Cross-user add-user enforcement (`login_add_user_enforcement`)**:
  `android.os.login_add_user_enforcement`
  (`frameworks/base/core/java/android/os/flags.aconfig:552`) is `ENABLED` and
  `READ_ONLY` in `cp3a`. `UserRepositoryImpl.isUserAdditionUnrestricted()`
  (`UserRepositoryImpl.kt:123-134, 248-256`) hides user creation on the login
  screen if any `USER_TYPE_FULL_SECONDARY` user has `DISALLOW_ADD_USER`.
  `ActionDisabledByAdminControllerFactory.createInstance()`
  (`ActionDisabledByAdminControllerFactory.java:49-50, 76-95`) returns
  `SupervisedDeviceActionDisabledByAdminController` when another supervised user
  enforces `DISALLOW_ADD_USER`, and `RestrictionUtils.getUsersWithRestriction()`
  (`RestrictionUtils.java:105-107`) includes secondary users in restriction
  lookups.

### 31.10.9 Lifting Main-User Profile Restrictions

Three `android.multiuser` flags marked `ENABLED` and `READ_ONLY` in `cp3a` relax
the legacy rule that restricted profiles to the single main user:

- **`private_profiles_for_all`**: As `multiuser.aconfig:181-185` notes, this flag
  and `profiles_for_all` have swapped names relative to their scope.
  `private_profiles_for_all` enables profiles for any regular user when
  `config_isMainUserPermanentAdmin` is false or
  `config_supportProfilesOnNonMainUser` is true (`UserInfo.java:559-567`). It
  also raises `USER_TYPE_PROFILE_PRIVATE`'s `maxAllowed` from `1` to
  `getMaxSwitchableUsers()` (`UserTypeFactory.java:325-326`). In
  `UserManagerService`, private-space auto-lock observers, timers, and
  keyguard-locked listeners iterate across all users instead of querying only
  `getMainUserIdUnchecked()` (`UserManagerService.java:702-908, 1099-1114`).
- **`profiles_for_all`**: Allows non-main regular users to host managed
  profiles (`USER_TYPE_PROFILE_MANAGED`) when
  `config_supportManagedProfileOnNonMainUser` is true (`UserInfo.java:546-557`).
- **`restricted_profiles_for_admins`**: Allows any admin user (`isAdmin()`) to
  host a `USER_TYPE_FULL_RESTRICTED` profile instead of requiring
  `isMainUnlogged()` (`UserInfo.java:535-539`,
  `UserManagerService.java:3746-3751`).

### 31.10.10 HSUM Hardening, Pre-Created User Retirement, Compliance Logger, and Admin Broadcast

Android 17 QPR2 (`cp3a` and `cp4a`) lands additional HSU isolation, user
lifecycle cleanup, compliance diagnostics, and admin state broadcasts:

- **HSUM provisioning (`hsu_device_provisioner`, `cp3a` `ENABLED`/`READ_ONLY`)**:
  `HsumBootUserInitializer` (`HsumBootUserInitializer.java:111-113, 373-376`)
  delegates provisioning observation to `HsuDeviceProvisioner`. Until
  provisioning completes, `HsuDeviceProvisioner` temporarily disables the HSU
  activities allowlist. Once provisioned, it marks `USER_SETUP_COMPLETE` on
  user 0, disables Setup Wizard home for user 0, and copies
  `BUGREPORT_IN_POWER_MENU` from the first full admin
  (`HsuDeviceProvisioner.java:77-244`).
- **HSUM runtime hardening (`cp3a` `ENABLED`/`READ_ONLY`)**:
  `hsu_app_management` enables HSU app badging and management
  (`UserTypeFactory.java:532-542`, `UserManager.java:6094-6096`).
  `hsu_denied_location` revokes location access on HSU and restricted profiles
  (`UserTypeFactory.java:459-513`, `UserManagerService.java:7331`). In SystemUI,
  `HsuCoordinator` (`HsuCoordinator.kt:67-75`) filters HSU notifications under
  `hsu_disable_notifications` and logs post status under
  `hsu_allowlist_notifications`. In backup,
  `BackupManagerService.isBackupActivatedForUser()`
  (`BackupManagerService.java:384`) activates backup for all non-guest full
  users under `backup_activated_for_all_users`.
- **Retiring pre-created users (`disable_precreated_users`, `cp4a` `ENABLED`/`READ_ONLY`)**:
  `UserManagerService.preCreateUserWithThrow()` throws
  `UnsupportedOperationException` (`UserManagerService.java:6559-6562`).
  `readUserLP()` converts any persisted `preCreated` record into a `partial`
  user so `cleanupPartialUsers()` deletes it at boot
  (`UserManagerService.java:6437-6445`).
- **Compliance logger service (`multiuser_compliance_logger_service`, `cp4a` `ENABLED`/`READ_ONLY`)**:
  `UserManagerService.LifeCycle.onStart()` publishes
  `MultiuserComplianceLogger` as the `"multiuser_compliance_logger"` binder
  service (`UserManagerService.java:1314-1317`,
  `MultiuserComplianceLogger.java:76-78`). It tracks deprecated main-user calls,
  userless context issues, HSU activities, and HSU notifications, and
  `MultiuserComplianceLogger.reset()` (`MultiuserComplianceLogger.java:625-627`)
  requires ADB shell identity (`ensureCalledByAdb()`).
- **Admin status change broadcast (`user_admin_status_changed_broadcast`, `cp4a` `ENABLED`/`READ_ONLY`)**:
  `UserManagerService.setUserAdminInternal()` (`UserManagerService.java:2868-2870`)
  and `revokeUserAdminInternal()` (`UserManagerService.java:2925-2927`) call
  `sendUserAdminStatusChangedBroadcast()` (`UserManagerService.java:2932-2939`).
  That helper broadcasts `UserManager.ACTION_USER_ADMIN_STATUS_CHANGED` with
  `Intent.EXTRA_USER` to `UserHandle.ALL` under
  `Manifest.permission.QUERY_USERS`.

---

## 31.11 Try It

### 31.11.1 Listing Users

```bash
# List all users with their details
adb shell pm list users

# More detailed output from UserManagerService
adb shell dumpsys user

# Just the user summary
adb shell cmd user list -v
```

Example output:
```
Users:
  UserInfo{0:Owner:4c13} running
    Type: android.os.usertype.full.SYSTEM
    Flags: 0x00004c13 (ADMIN|PRIMARY|FULL|SYSTEM|MAIN)
    State: RUNNING_UNLOCKED
  UserInfo{10:Guest:504} running
    Type: android.os.usertype.full.GUEST
    Flags: 0x00000504 (GUEST|FULL|EPHEMERAL)
    State: -
  UserInfo{11:Work profile:1030} running
    Type: android.os.usertype.profile.MANAGED
    Flags: 0x00001030 (MANAGED_PROFILE|INITIALIZED|PROFILE)
    profileGroupId: 0
    State: RUNNING_UNLOCKED
```

### 31.11.2 Creating Users

```bash
# Create a secondary user
adb shell pm create-user "Test User"

# Create a guest
adb shell pm create-user --guest "Guest"

# Create a managed profile (work profile) for user 0
adb shell pm create-user --profileOf 0 --managed "Work"

# Create a private profile
adb shell pm create-user --profileOf 0 \
    --user-type android.os.usertype.profile.PRIVATE "Private"
```

### 31.11.3 Switching Users

```bash
# Switch to user 10
adb shell am switch-user 10

# Check current foreground user
adb shell am get-current-user

# Switchability is computed by UserManager.getUserSwitchability();
# inspect the relevant state in the service dump
adb shell dumpsys user
```

### 31.11.4 Managing Profiles

```bash
# Quiet mode has no `cmd user` shell command; it is toggled
# programmatically via UserManager.requestQuietModeEnabled()
# (e.g. from Settings or the launcher's work-apps toggle)

# Check if a user is a profile
adb shell cmd user is-profile 11

# Get profile parent
adb shell cmd user get-profile-parent 11
```

### 31.11.5 User Restrictions

```bash
# Set a restriction on user 10
adb shell pm set-user-restriction --user 10 no_install_apps 1

# Clear a restriction
adb shell pm set-user-restriction --user 10 no_install_apps 0

# List restrictions for a user
adb shell dumpsys user | grep -A 20 "UserInfo{10"
```

Common restrictions:

| Restriction | Effect |
|---|---|
| `no_install_apps` | Cannot install apps |
| `no_uninstall_apps` | Cannot uninstall apps |
| `no_share_location` | Cannot share location |
| `no_outgoing_calls` | Cannot make outgoing calls |
| `no_sms` | Cannot send SMS |
| `no_config_wifi` | Cannot configure WiFi |
| `no_remove_user` | Cannot remove this user |
| `no_user_switch` | Cannot switch away from this user |

### 31.11.6 Inspecting Storage Layout

```bash
# List per-user data directories
adb shell ls -la /data/user/

# CE storage for user 10
adb shell ls /data/user/10/

# DE storage for user 10
adb shell ls /data/user_de/10/

# User metadata files
adb shell ls /data/system/users/

# Read a user's XML metadata (requires root)
adb shell cat /data/system/users/10.xml
```

### 31.11.7 Removing Users

```bash
# Remove user 10 (and all its profiles)
adb shell pm remove-user 10

# Force remove (even if currently running)
adb shell pm remove-user --set-ephemeral-if-in-use 10
```

### 31.11.8 Monitoring User Events

```bash
# Watch for user-related broadcasts
adb logcat -s ActivityManager | grep -i "user"

# Monitor UserManagerService logs
adb logcat -s UserManagerService

# Watch user state changes
adb logcat | grep -E "onUserStart|onUserStop|switchUser|UserState"
```

### 31.11.9 Checking User Visibility

```bash
# Check if a specific user is visible
adb shell cmd user is-user-visible 10

# Check visibility on a specific display
adb shell cmd user is-user-visible --display 2 10

# Visible users and display assignments appear in the service dump
adb shell dumpsys user
```

### 31.11.10 Private Space Operations

```bash
# Create Private Space profile
adb shell pm create-user --profileOf 0 \
    --user-type android.os.usertype.profile.PRIVATE "Private"

# Locking/unlocking Private Space is quiet mode, toggled via
# UserManager.requestQuietModeEnabled() — there is no
# `cmd user` shell equivalent

# Check whether the private profile type is available on this device
adb shell pm get-max-users --user-type android.os.usertype.profile.PRIVATE
```

### 31.11.11 Headless System User Mode Testing

```bash
# Check if device is in headless system user mode
adb shell getprop ro.fw.mu.headless_system_user

# Check if HSU acts as a login screen (requires is_hsu_login_test_api)
adb shell cmd user is-headless-system-user-login-screen

# Emulate headless system user mode (sets
# persist.debug.user_mode_emulation=headless and reboots;
# never set the property directly)
adb shell cmd user set-system-user-mode-emulation --reboot headless

# Check boot strategy
adb shell getprop persist.user.hsum_boot_strategy
```

### 31.11.12 User Type Inspection

```bash
# Each user's type is printed in the service dump ("Type: ...")
adb shell dumpsys user | grep -E "UserInfo|Type:"

# Inspect user properties
adb shell dumpsys user | grep -A 30 "UserProperties"
```

### 31.11.13 Performance Monitoring

```bash
# Time user creation
adb shell cmd user create-user --timed "Performance Test"

# Monitor user start time
adb logcat -s SystemServerTiming | grep -i user

# Check user start/unlock timing
adb shell dumpsys user | grep -E "Start time|Unlock time"
```

### 31.11.14 Multi-User Debugging Checklist

When investigating multi-user issues, check these in order:

1. **User exists and is correct type:**
   ```bash
   adb shell pm list users
   adb shell dumpsys user | grep -E "UserInfo|Type:"
   ```

2. **User is running and unlocked:**
   ```bash
   adb shell am get-started-user-state <userId>
   ```

3. **Profile group is correct:**
   ```bash
   adb shell dumpsys user | grep -E "UserInfo|parentId"
   ```

4. **Storage is prepared:**
   ```bash
   adb shell ls /data/user/<userId>/
   adb shell ls /data/user_de/<userId>/
   ```

5. **User restrictions are as expected:**
   ```bash
   adb shell dumpsys user | grep -A 5 "Restrictions:"
   ```

6. **Packages are installed:**
   ```bash
   adb shell pm list packages --user <userId>
   ```

7. **Cross-profile intent filters are configured:**
   ```bash
   # See the "Cross-profile intent filters" section of the package dump
   adb shell dumpsys package
   ```

---

## Summary

Android's multi-user system is a deeply integrated framework spanning from Linux kernel
UID isolation through system services to user-facing UI:

- **`UserManagerService`** is the central authority, managing user metadata in
  `/data/system/users/`, enforcing limits, and coordinating user lifecycle events

- **User types** defined in `UserTypeFactory` create a type-safe, extensible
  system. Each category (full user, profile, system) carries its own properties,
  restrictions, badges, and cross-profile rules

- **Profiles** (work, private, clone) run within a parent user's context, sharing
  the same foreground session but with isolated storage and process identity

- **Private Space** adds a hidden, self-managed profile with auto-locking, entry
  point hiding, and mandatory authentication -- filling the gap between work
  profiles and full user separation

- **Per-user CE/DE storage** with file-based encryption ensures data isolation both
  at rest and before unlock. `UserDataPreparer` creates and destroys these
  storage areas

- **User switching** involves coordinated action across `ActivityManagerService`,
  `WindowManagerService`, and every user-aware system service, managed through the
  `UserVisibilityMediator` which supports multiple display modes (SUSD, MUMD, MUPAND)

- **Lifecycle management** follows strict ordering. Creation comes with storage
  preparation. Starting goes through locked and unlocked states. Stopping comes
  with process cleanup, and removal with storage destruction. All of these steps are tracked through broadcasts and
  lifecycle listeners

The multi-user architecture is one of Android's most pervasive features, touching
virtually every system service and defining the security boundaries for all user data.

---

