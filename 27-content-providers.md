# Chapter 27: Content Providers

Content providers are one of Android's four foundational application components.
Unlike activities, services, and broadcast receivers, they exist purely to
broker structured data across process boundaries.  A dialer app looks up a
phone number, a gallery app enumerates photos, or the system reads a
brightness setting.  In each case, a content provider mediates the
transaction.

This chapter
walks through the framework machinery that makes content providers work.  It
covers the Binder transport layer, URI routing, and the concrete
implementations that ship with every Android device.  It refers to the actual
AOSP source at every step.

---

## 27.1 ContentProvider Architecture

### 27.1.1 The Big Picture

A content provider is an in-process object that exposes a relational (or
relational-like) data interface to other processes.  Callers never instantiate a
provider directly.  Instead, they go through `ContentResolver`.  It resolves
an authority string, acquires a Binder handle to the remote provider, and
marshals arguments over IPC.

```
frameworks/base/core/java/android/content/ContentProvider.java
frameworks/base/core/java/android/content/ContentResolver.java
frameworks/base/core/java/android/content/ContentProviderNative.java
frameworks/base/core/java/android/content/IContentProvider.java
```

```mermaid
graph LR
    subgraph "Client Process"
        A["Application Code"] --> B["ContentResolver"]
        B --> C["ContentProviderProxy<br/>(Binder proxy)"]
    end

    subgraph "Binder Driver (kernel)"
        K["binder transaction"]
    end

    C -- "IPC" --> K
    K --> D

    subgraph "Provider Process"
        D["ContentProviderNative<br/>(Binder stub)"] --> E["Transport<br/>(inner class)"]
        E --> F["ContentProvider<br/>(your subclass)"]
        F --> G["SQLiteDatabase /<br/>File / Network"]
    end

    style B fill:#4da6e8,stroke:#333,color:#000
    style F fill:#4de84d,stroke:#333,color:#000
```

The critical classes in this path are:

| Class | Role | Source |
|-------|------|--------|
| `ContentResolver` | Client-side facade; resolves authorities, acquires providers | `frameworks/base/core/java/android/content/ContentResolver.java` |
| `ContentProviderProxy` | Hand-written Binder proxy inside `ContentProviderNative` | `frameworks/base/core/java/android/content/ContentProviderNative.java` |
| `ContentProviderNative` | Binder stub that dispatches incoming Parcel transactions | Same file |
| `ContentProvider.Transport` | Inner class extending `ContentProviderNative`; enforces permissions before delegating | `frameworks/base/core/java/android/content/ContentProvider.java` |
| `ContentProvider` | The abstract base class that provider authors subclass | Same file |
| `IContentProvider` | The IPC interface definition (hand-written, not AIDL) | `frameworks/base/core/java/android/content/IContentProvider.java` |

### 27.1.2 The IContentProvider Interface

Unlike most Android IPC interfaces, `IContentProvider` is not generated from
an `.aidl` file.  It is a hand-written Java interface extending `IInterface`:

```java
// frameworks/base/core/java/android/content/IContentProvider.java
public interface IContentProvider extends IInterface {
    Cursor query(@NonNull AttributionSource attributionSource, Uri url,
            @Nullable String[] projection,
            @Nullable Bundle queryArgs,
            @Nullable ICancellationSignal cancellationSignal)
            throws RemoteException;

    Uri insert(@NonNull AttributionSource attributionSource,
            Uri url, ContentValues initialValues, Bundle extras)
            throws RemoteException;

    int delete(@NonNull AttributionSource attributionSource,
            Uri url, Bundle extras)
            throws RemoteException;

    int update(@NonNull AttributionSource attributionSource,
            Uri url, ContentValues values, Bundle extras)
            throws RemoteException;

    // ... plus getType, openFile, openAssetFile, call, etc.
}
```

Each method carries an `AttributionSource` that chains the calling UID,
package name, and any downstream attribution.  This replaced the older
`callingPkg` string parameter to support attribution chains across multiple
hops.

### 27.1.3 The URI Scheme

Every content provider is addressed through a `content://` URI:

```
content://authority/path/to/resource
  ^         ^          ^
  |         |          +-- Provider-interpreted path segments
  |         +------------- Registered authority (unique per provider)
  +----------------------- Scheme (always "content")
```

For example:

```
content://media/external/images/media/42
content://com.android.contacts/contacts/lookup/0n3A.../5
content://settings/system/screen_brightness
content://com.android.externalstorage.documents/document/primary%3ADownload%2Ffile.pdf
```

`ContentResolver` declares the scheme constant:

```java
// frameworks/base/core/java/android/content/ContentResolver.java (line 297)
public static final String SCHEME_CONTENT = "content";
```

### 27.1.4 The UriMatcher

Providers use `android.content.UriMatcher` to map incoming URI patterns to
integer codes.  This is particularly visible in the `LocalUriMatcher` inside
MediaProvider:

```java
// packages/providers/MediaProvider/src/com/android/providers/media/LocalUriMatcher.java
static final int IMAGES_MEDIA        = 1;
static final int IMAGES_MEDIA_ID     = 2;
static final int AUDIO_MEDIA         = 100;
static final int AUDIO_MEDIA_ID      = 101;
static final int VIDEO_MEDIA         = 200;
static final int VIDEO_MEDIA_ID      = 201;
static final int FILES               = 700;
static final int FILES_ID            = 701;
static final int DOWNLOADS           = 800;
static final int DOWNLOADS_ID        = 801;
static final int PICKER_ID           = 901;
```

The matcher is populated with URI patterns containing wildcards (`*` for a
single segment, `#` for a numeric segment):

```java
mPublic.addURI(authority, "*/images/media",   IMAGES_MEDIA);
mPublic.addURI(authority, "*/images/media/#",  IMAGES_MEDIA_ID);
mPublic.addURI(authority, "*/audio/media",     AUDIO_MEDIA);
```

At query time, `MediaProvider.queryInternal()` computes the match code via
`matchUri()`.  It passes the code down to `getQueryBuilder()` /
`getQueryBuilderInternal()`.  The large `switch (match)` statement in these
methods selects the backing table and projection map for the query.

### 27.1.5 CRUD Operations

The four primary operations map directly to SQL semantics:

```mermaid
graph TD
    A["ContentResolver.query()"] --> B["Provider.query()"]
    C["ContentResolver.insert()"] --> D["Provider.insert()"]
    E["ContentResolver.update()"] --> F["Provider.update()"]
    G["ContentResolver.delete()"] --> H["Provider.delete()"]

    B --> I["SELECT ... FROM ..."]
    D --> J["INSERT INTO ..."]
    F --> K["UPDATE ... SET ..."]
    H --> L["DELETE FROM ..."]

    style A fill:#4da6e8,stroke:#333,color:#000
    style C fill:#4de84d,stroke:#333,color:#000
    style E fill:#e8d44d,stroke:#333,color:#000
    style G fill:#e87d4d,stroke:#333,color:#000
```

Starting with Android O, the framework encourages structured query arguments
(key-value Bundles) over raw SQL strings.  The relevant constants in
`ContentResolver`:

```java
// frameworks/base/core/java/android/content/ContentResolver.java
public static final String QUERY_ARG_SQL_SELECTION = "android:query-arg-sql-selection";
public static final String QUERY_ARG_SQL_SELECTION_ARGS = "android:query-arg-sql-selection-args";
public static final String QUERY_ARG_SQL_SORT_ORDER = "android:query-arg-sql-sort-order";
public static final String QUERY_ARG_SQL_GROUP_BY = "android:query-arg-sql-group-by";
public static final String QUERY_ARG_SQL_LIMIT = "android:query-arg-sql-limit";
public static final String QUERY_ARG_SORT_COLUMNS = "android:query-arg-sort-columns";
public static final String QUERY_ARG_SORT_DIRECTION = "android:query-arg-sort-direction";
```

### 27.1.6 The call() Method

Beyond CRUD, `ContentProvider.call()` provides an escape hatch for arbitrary
RPC-style interactions.  The provider interprets the method name and returns a
`Bundle`:

```java
// frameworks/base/core/java/android/content/ContentProvider.java (line 2752)
public @Nullable Bundle call(@NonNull String authority, @NonNull String method,
        @Nullable String arg, @Nullable Bundle extras) {
    return call(method, arg, extras);
}
```

`SettingsProvider` (see Section 50.4) uses this pattern heavily.  For
performance reasons, it routes nearly all reads and writes through `call()`
instead of the standard CRUD methods.

### 27.1.7 Binder Transport Details

The `ContentProvider.Transport` inner class extends `ContentProviderNative`
(the Binder stub) and wraps every incoming call with permission enforcement:

```java
// frameworks/base/core/java/android/content/ContentProvider.java (line 241)
class Transport extends ContentProviderNative {
    @Override
    public Cursor query(@NonNull AttributionSource attributionSource, Uri uri,
            @Nullable String[] projection, @Nullable Bundle queryArgs,
            @Nullable ICancellationSignal cancellationSignal) {
        uri = validateIncomingUri(uri);
        uri = maybeGetUriWithoutUserId(uri);
        if (enforceReadPermission(attributionSource, uri)
                != PermissionChecker.PERMISSION_GRANTED) {
            // Return empty cursor with correct columns
            if (projection != null) {
                return new MatrixCursor(projection, 0);
            }
            // ...
        }
        // ... delegate to mInterface.query()
    }
}
```

Key points about the transport:

1. **URI validation** -- `validateIncomingUri()` does three things.  It
   verifies the authority belongs to this provider.  It throws a
   `SecurityException` for URIs carrying another user's ID when cross-user
   redirection is not permitted.  It also normalizes empty path segments.  A separate `maybeGetUriWithoutUserId()` call then
   strips the embedded user ID; the `INTERACT_ACROSS_USERS` /
   `INTERACT_ACROSS_USERS_FULL` check lives in `ContentProvider.checkUser()`.
2. **Permission enforcement** -- `enforceReadPermission()` and
   `enforceWritePermission()` check the provider's declared read/write
   permissions, path-level permissions, and AppOps.
3. **Cursor adaptation** -- For cross-process queries, the resulting `Cursor` is
   wrapped in a `CursorToBulkCursorAdaptor` that shares a `CursorWindow`
   (backed by shared memory) with the client.  The client receives a
   `BulkCursorDescriptor` containing the window's file descriptor.

```mermaid
sequenceDiagram
    participant App as Client App
    participant CR as ContentResolver
    participant BP as Binder Proxy
    participant BS as Binder Stub (Transport)
    participant CP as ContentProvider

    App->>CR: query(uri, projection, ...)
    CR->>CR: acquireUnstableProvider(uri)
    CR->>BP: query(attributionSource, uri, ...)
    BP->>BS: onTransact(QUERY_TRANSACTION, Parcel)
    BS->>BS: validateIncomingUri(uri)
    BS->>BS: enforceReadPermission(...)
    BS->>CP: query(uri, projection, queryArgs, ...)
    CP-->>BS: Cursor
    BS->>BS: CursorToBulkCursorAdaptor(cursor)
    BS-->>BP: BulkCursorDescriptor (via Parcel)
    BP-->>CR: BulkCursorToCursorAdaptor
    CR-->>App: Cursor (backed by shared memory)
```

### 27.1.8 Stable vs. Unstable Provider References

`ContentResolver` distinguishes between two kinds of provider references:

- **Unstable** (`acquireUnstableProvider`) -- If the provider crashes, the
  reference becomes invalid, but the client process is not killed.
- **Stable** (`acquireProvider`) -- A stronger binding; historically, a
  provider crash would also kill the client.

The resolver first tries an unstable reference.  If the provider dies
(`DeadObjectException`), it calls `unstableProviderDied()`, then retries with a
stable reference:

```java
// frameworks/base/core/java/android/content/ContentResolver.java (around line 2121)
try {
    fd = unstableProvider.openTypedAssetFile(...);
} catch (DeadObjectException e) {
    unstableProviderDied(unstableProvider);
    stableProvider = acquireProvider(uri);
    fd = stableProvider.openTypedAssetFile(...);
}
```

### 27.1.9 ContentProviderClient

For repeated calls to the same authority, `ContentProviderClient` avoids
repeated provider lookups:

```java
ContentProviderClient client = resolver.acquireContentProviderClient("media");
try {
    Cursor c = client.query(uri, null, null, null);
    // ... use cursor
} finally {
    client.close();
}
```

The client holds either a stable or unstable reference and implements the same
`ContentInterface` as `ContentResolver`, but shortcuts the authority resolution
step.

### 27.1.10 Batch Operations

`ContentProviderOperation` allows multiple CRUD operations to be sent as a
single IPC call, which the provider can execute inside a transaction:

```java
// frameworks/base/core/java/android/content/ContentProvider.java (line 2715)
public @NonNull ContentProviderResult[] applyBatch(@NonNull String authority,
        @NonNull ArrayList<ContentProviderOperation> operations)
        throws OperationApplicationException {
    return applyBatch(operations);
}

public @NonNull ContentProviderResult[] applyBatch(
        @NonNull ArrayList<ContentProviderOperation> operations)
        throws OperationApplicationException {
    final int numOperations = operations.size();
    final ContentProviderResult[] results = new ContentProviderResult[numOperations];
    for (int i = 0; i < numOperations; i++) {
        results[i] = operations.get(i).apply(this, results, i);
    }
    return results;
}
```

Providers like `ContactsProvider2` override `applyBatch()` to wrap the entire
set in a SQLite transaction, dramatically improving performance for bulk
contact syncs.

### 27.1.11 File Descriptor Passing

Content providers can pass raw file descriptors across process boundaries using
`openFile()` and `openAssetFile()`.  This is how MediaProvider delivers actual
media data without copying bytes through Binder:

```java
// ContentResolver.java (line 1579)
public final @Nullable InputStream openInputStream(@NonNull Uri uri)
        throws FileNotFoundException {
    Objects.requireNonNull(uri, "uri");
    String scheme = uri.getScheme();
    if (SCHEME_ANDROID_RESOURCE.equals(scheme)) {
        OpenResourceIdResult r = getResourceId(uri);
        return r.r.openRawResource(r.id);
    } else if (SCHEME_FILE.equals(scheme)) {
        return new FileInputStream(uri.getPath());
    } else {
        AssetFileDescriptor fd = openAssetFileDescriptor(uri, "r", null);
        return fd != null ? fd.createInputStream() : null;
    }
}
```

The `openInputStream()` / `openOutputStream()` convenience methods handle three
URI schemes:

| Scheme | Resolution |
|--------|-----------|
| `content://` | Opens via `ContentProvider.openAssetFile()` over Binder |
| `android.resource://` | Opens a raw resource from the named package |
| `file://` | Opens the local filesystem path directly |

For `content://` URIs, the provider returns a `ParcelFileDescriptor` (which
wraps a Linux file descriptor that can cross process boundaries via Binder).
The file descriptor modes supported are:

| Mode | Meaning |
|------|---------|
| `"r"` | Read-only |
| `"w"` | Write-only (truncation behavior is provider-specific) |
| `"wt"` | Write-only with truncation |
| `"wa"` | Write-only append |
| `"rw"` | Read-write |
| `"rwt"` | Read-write with truncation |

In Android 17, `ContentProvider.Transport` sanitizes the mode string before
delegating to the provider.  Suppose a caller asks to open a file with the
truncate (`t`) or append (`a`) bit set but without the write (`w`) bit.  The
transport then silently drops those bits.  This stops a nominally read-only
open from mutating the file.  The logic lives in `Transport.validateFileMode()`,
which the transport calls from both `openFile()` and `openAssetFile()`:

```java
// frameworks/base/core/java/android/content/ContentProvider.java (line 794)
private String validateFileMode(String mode) {
    // We currently only support the following modes: r, w, wt, wa, rw, rwt
    if (mode != null && mode.indexOf('w') == -1) {
        // Don't allow truncation without write
        if (mode.indexOf('t') != -1) {
            mode = mode.replace("t", "");
        }
        // Don't allow appending without write
        if (mode.indexOf('a') != -1) {
            mode = mode.replace("a", "");
        }
    }
    return mode;
}
```

The dropping is deliberately silent (rather than throwing) to avoid breaking
apps that pass sloppy mode strings.  The sanitized mode is what actually
reaches `enforceFilePermission()` and the provider's `openFile()`.

### 27.1.12 The CursorWindow and Shared Memory

When a `Cursor` travels across process boundaries, the actual data is not
serialized into a Parcel.  Instead, the framework uses a `CursorWindow` --
a chunk of shared memory (via `ashmem` / `memfd`) -- that both processes can
read:

```mermaid
graph LR
    subgraph "Provider Process"
        A["SQLiteCursor"] --> B["CursorWindow<br/>(shared memory)"]
    end

    subgraph "Client Process"
        C["BulkCursorToCursorAdaptor"] --> B
    end

    D["CursorToBulkCursorAdaptor"] --> B

    style B fill:#e8d44d,stroke:#333,color:#000
```

The `CursorToBulkCursorAdaptor` (provider side) wraps the cursor and exposes
it through the `IBulkCursor` Binder interface.  The `BulkCursorToCursorAdaptor`
(client side) provides a standard `Cursor` interface backed by the shared
memory window.

The `CursorWindow` size is not a hardcoded constant; it is read from a
device resource and cached on first use:

```java
// frameworks/base/core/java/android/database/CursorWindow.java (line 784)
private static int getCursorWindowSize() {
    if (sCursorWindowSize < 0) {
        // The cursor window size. resource xml file specifies the value in kB.
        // convert it to bytes here by multiplying with 1024.
        sCursorWindowSize = Resources.getSystem().getInteger(
                com.android.internal.R.integer.config_cursorWindowSize) * 1024;
    }
    return sCursorWindowSize;
}
```

The default value of `config_cursorWindowSize` is 2048 (KB), giving a 2 MB
window, but a device overlay can change it.  If a query result exceeds the
window, the cursor automatically paginates by filling the window on demand as
the client iterates.

### 27.1.13 ContentValues

`ContentValues` is the standard container for column-value pairs passed to
`insert()` and `update()`.  It is essentially a `HashMap<String, Object>`
that implements `Parcelable`:

```java
ContentValues values = new ContentValues();
values.put(MediaStore.MediaColumns.DISPLAY_NAME, "photo.jpg");
values.put(MediaStore.MediaColumns.MIME_TYPE, "image/jpeg");
values.put(MediaStore.MediaColumns.RELATIVE_PATH, "DCIM/Camera");
Uri uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values);
```

Values are type-safe: the `put()` method is overloaded for `String`, `Byte`,
`Short`, `Integer`, `Long`, `Float`, `Double`, `Boolean`, and `byte[]`.

### 27.1.14 ContentUris Utility

The `ContentUris` utility class provides helper methods for working with
content URIs that end in a numeric ID:

```java
// Append an ID to a base URI
Uri itemUri = ContentUris.withAppendedId(
    MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 42);
// Result: content://media/external/images/media/42

// Parse the ID from a URI
long id = ContentUris.parseId(itemUri);
// Result: 42
```

### 27.1.15 Thread Safety

Content provider methods (`query`, `insert`, `update`, `delete`) can be called
from multiple Binder threads concurrently.  The Javadoc in `ContentProvider`
explicitly states this:

```
Data access methods (such as insert and update) may be called from many
threads at once, and must be thread-safe.  Other methods (such as onCreate)
are only called from the application main thread.
```

Providers backed by SQLite benefit from SQLite's built-in locking.  Providers
with in-memory data structures must use their own synchronization.

---

## 27.2 ContentProvider Lifecycle

### 27.2.1 Provider Declaration

Every content provider must be declared in `AndroidManifest.xml`:

```xml
<provider
    android:name=".MyContentProvider"
    android:authorities="com.example.myprovider"
    android:exported="true"
    android:readPermission="com.example.READ_DATA"
    android:writePermission="com.example.WRITE_DATA"
    android:multiprocess="false" />
```

Key attributes:

| Attribute | Purpose |
|-----------|---------|
| `authorities` | Semicolon-separated list of authority strings |
| `exported` | Whether other apps can access this provider |
| `readPermission` | Permission required for read operations |
| `writePermission` | Permission required for write operations |
| `grantUriPermissions` | Whether temporary URI permission grants are allowed |
| `multiprocess` | If true, instantiated in each client process (rare) |
| `initOrder` | Relative ordering among providers in the same process |

### 27.2.2 Authority Registration

At install time, `PackageManagerService` parses the manifest and records the
authority-to-provider mapping.  When `ContentResolver` receives a URI, it asks
`ActivityManagerService` to resolve the authority:

```mermaid
sequenceDiagram
    participant CR as ContentResolver
    participant AMS as ActivityManagerService
    participant PMS as PackageManagerService
    participant Proc as Provider Process

    CR->>AMS: getContentProvider(authority)
    AMS->>PMS: resolveContentProvider(authority)
    PMS-->>AMS: ProviderInfo
    AMS->>AMS: Is provider process running?
    alt Process not running
        AMS->>Proc: Start process
        Proc->>Proc: Create Application
        Proc->>Proc: installProvider()
        Proc->>Proc: provider.onCreate()
        Proc-->>AMS: publishContentProviders(providers)
    end
    AMS-->>CR: IContentProvider (Binder handle)
```

### 27.2.3 Process Start and Provider Initialization

When `ActivityThread` creates an application, it installs all providers declared
for that process *before* calling `Application.onCreate()`:

```
ActivityThread.handleBindApplication()
  -> installContentProviders(app, providers)
       -> for each ProviderInfo:
            installProvider(context, holder, info, ...)
              -> provider = instantiate via reflection
              -> provider.attachInfo(context, info)
                   -> set authority, permissions, flags
                   -> provider.onCreate()
  -> mInstrumentation.callApplicationOnCreate(app)
```

This ordering is critical: providers are available before the app's `onCreate()`
runs, which means any initialization in `Application.onCreate()` can already
use content providers.

### 27.2.4 The attachInfo() Method

`ContentProvider.attachInfo()` is the framework's initialization hook:

```java
// frameworks/base/core/java/android/content/ContentProvider.java (line 2665)
private void attachInfo(Context context, ProviderInfo info, boolean testing) {
    mNoPerms = testing;
    mCallingAttributionSource = new ThreadLocal<>();

    // Only allow it to be set once, so after the content service gives
    // this to us clients can't change it.
    if (mContext == null) {
        mContext = context;
        if (context != null && mTransport != null) {
            mTransport.mAppOpsManager = (AppOpsManager) context.getSystemService(
                    Context.APP_OPS_SERVICE);
        }
        mMyUid = Process.myUid();
        if (info != null) {
            setReadPermission(info.readPermission);
            setWritePermission(info.writePermission);
            setPathPermissions(info.pathPermissions);
            mExported = info.exported;
            mSingleUser = (info.flags & ProviderInfo.FLAG_SINGLE_USER) != 0;
            mSystemUserOnly = (info.flags & ProviderInfo.FLAG_SYSTEM_USER_ONLY) != 0;
            setAuthorities(info.authority);
        }
        if (Build.IS_DEBUGGABLE) {
            setTransportLoggingEnabled(Log.isLoggable(getClass().getSimpleName(),
                    Log.VERBOSE));
        }
        ContentProvider.this.onCreate();
    }
}
```

Key observations:

1. `attachInfo()` can only be called once (guarded by `mContext == null`).
2. Permission strings, path permissions, and export status come from the
   `ProviderInfo` parsed from the manifest.
3. `onCreate()` is called at the end -- this is where subclasses perform
   database initialization.

### 27.2.5 Provider Lifecycle States

Unlike activities, content providers have a simple lifecycle:

```mermaid
stateDiagram-v2
    [*] --> Created: instantiated via reflection
    Created --> Attached: attachInfo
    Attached --> Active: onCreate returns true
    Active --> Active: query / insert / update / delete / call
    Active --> Shutdown: shutdown - test only
    Active --> Dead: process killed
    Shutdown --> [*]
    Dead --> [*]
```

Providers do not have pause/resume/stop states.  Once created, they remain
active for the entire lifetime of their hosting process.  The system may kill
the process at any time (based on OOM-adj scores), which implicitly destroys
all providers within it.

### 27.2.6 Multi-Authority Providers

A single `ContentProvider` subclass can declare multiple authorities separated
by semicolons.  Internally, `setAuthorities()` splits the string:

```java
// frameworks/base/core/java/android/content/ContentProvider.java
private String mAuthority;
private String[] mAuthorities;
```

Since most providers have only one authority, both a `String` and a `String[]`
field are maintained for performance.

### 27.2.7 Single-User and System-User-Only Providers

Two special flags in `ProviderInfo` control multi-user behavior:

- `FLAG_SINGLE_USER` -- The provider runs in user 0's process and serves all
  users.  TelephonyProvider uses this pattern (its providers declare
  `android:singleUser="true"`): there is one process, but it handles URIs
  that embed a user ID.  (MediaProvider, by contrast, runs one instance per
  user.)
- `FLAG_SYSTEM_USER_ONLY` -- The provider is only available to the system user
  (user 0).

### 27.2.8 initOrder and Provider Ordering

When multiple providers share the same process, `android:initOrder` controls
their initialization sequence.  Higher values are initialized first.  This is
important when one provider depends on another being available during its
`onCreate()`.

### 27.2.9 Provider Death and Restart

When a provider's process dies (OOM kill, crash, etc.), the system handles
recovery automatically:

1. Clients holding unstable references get `DeadObjectException` on the next
   call.  `ContentResolver` catches this and transparently re-acquires the
   provider (which may trigger a new process start).

2. Clients holding stable references historically were killed along with the
   provider.  Modern Android is more lenient, but the framework still
   distinguishes between the two reference types.

3. `ContentObserver` registrations are maintained by `ContentService` in
   `system_server`, so they survive provider restarts.  However, any pending
   cursor data in shared memory is lost.

```mermaid
sequenceDiagram
    participant App as Client App
    participant CR as ContentResolver
    participant AMS as ActivityManagerService
    participant Provider as Provider Process

    Provider->>Provider: Process crashes
    App->>CR: query(uri)
    CR->>Provider: IPC call
    Note over CR,Provider: DeadObjectException!
    CR->>CR: unstableProviderDied()
    CR->>AMS: getContentProvider(authority)
    AMS->>Provider: Restart process
    Provider->>Provider: onCreate()
    Provider-->>AMS: publishContentProviders()
    AMS-->>CR: New IContentProvider handle
    CR->>Provider: Retry query
    Provider-->>CR: Cursor
    CR-->>App: Cursor
```

### 27.2.10 Multi-Process Providers

Setting `android:multiprocess="true"` causes the provider to be instantiated
in each client process instead of the provider's own process.  This eliminates
IPC overhead but means:

- Each instance operates on its own copy of data structures.
- File-based databases may cause locking contention.
- The provider must be safe for use across multiple independent instances.

In practice, `multiprocess` providers are rare.  They are mainly useful for
read-only providers or those backed by in-memory data.

---

## 27.3 MediaStore and MediaProvider

### 27.3.1 Overview

MediaProvider is the most complex content provider in AOSP.  It manages every
image, video, audio file, and download on the device.  The provider is
delivered as a Mainline module (`com.android.providers.media.module`) inside the
`com.android.mediaprovider` APEX.  That APEX (`packages/providers/MediaProvider/apex/Android.bp:26-30`)
also bundles `Photopicker` and, starting in Android 17 QPR2, the `Signature` app.
`MediaProvider` also declares a network security config at
`packages/providers/MediaProvider/res/xml/network_security_config.xml`
(`AndroidManifest.xml:114`).

```
packages/providers/MediaProvider/src/com/android/providers/media/MediaProvider.java
```

`MediaProvider.java` is one of the largest single source files in AOSP.
It extends `ContentProvider` directly:

```java
// packages/providers/MediaProvider/.../MediaProvider.java (line 420)
public class MediaProvider extends ContentProvider {
```

### 27.3.2 Authority and Content URIs

MediaProvider registers the authority `media`.  Its URIs follow a structured
pattern:

```
content://media/<volume>/<media-type>/<table>[/<id>]
```

| URI Pattern | Match Code | Description |
|-------------|-----------|-------------|
| `content://media/*/images/media` | `IMAGES_MEDIA` (1) | All images on a volume |
| `content://media/*/images/media/#` | `IMAGES_MEDIA_ID` (2) | Single image by ID |
| `content://media/*/audio/media` | `AUDIO_MEDIA` (100) | All audio files |
| `content://media/*/audio/media/#` | `AUDIO_MEDIA_ID` (101) | Single audio by ID |
| `content://media/*/video/media` | `VIDEO_MEDIA` (200) | All video files |
| `content://media/*/video/media/#` | `VIDEO_MEDIA_ID` (201) | Single video by ID |
| `content://media/*/file` | `FILES` (700) | All files (any type) |
| `content://media/*/file/#` | `FILES_ID` (701) | Single file by ID |
| `content://media/*/downloads` | `DOWNLOADS` (800) | Downloaded files |
| `content://media/*/downloads/#` | `DOWNLOADS_ID` (801) | Single download by ID |
| `content://media/*/deleted_files` | `DELETED_FILES` (802) | Deleted external items (Android 17 QPR2, `enable_deleted_files_api`) |

The `*` volume segment is typically `internal` or `external_primary`, but can
also be a UUID for removable storage.

### 27.3.3 The Volume System

`MediaVolume` represents a storage volume within MediaProvider:

```java
// packages/providers/MediaProvider/.../MediaVolume.java (line 45)
public final class MediaVolume implements Parcelable {
    private final @NonNull String mName;      // e.g., "external_primary"
    private final @Nullable UserHandle mUser; // null for public volumes
    private final @Nullable File mPath;       // mount point
    private final @Nullable String mId;       // e.g., "external;0"
    private final boolean mExternallyManaged; // managed outside Android
    private final boolean mPublicVolume;      // accessible to all users
}
```

MediaProvider maintains exactly two SQLite databases: `internal.db` for
system media and `external.db` for everything else.  All external volumes --
the primary emulated storage *and* removable cards -- share `external.db`,
with rows distinguished by the `volume_name` column.  (Per-volume
`external-<uuid>.db` files are a legacy layout; `isMediaDatabaseName()` still
recognizes the pattern only so stale files can be cleaned up.)

```mermaid
graph TD
    subgraph "MediaProvider Databases"
        A["internal.db<br/>(system media)"]
        B["external.db<br/>(all external volumes,<br/>rows keyed by volume_name)"]
    end

    subgraph "Storage Volumes"
        D["/system/media"] --> A
        E["/storage/emulated/0"] --> B
        F["/storage/1234-ABCD"] --> B
    end

    style A fill:#4da6e8,stroke:#333,color:#000
    style B fill:#4de84d,stroke:#333,color:#000
```

The `VolumeCache` class tracks the volumes that are available and maps volume
names to their mount and scan paths.  It has no knowledge of the databases.

### 27.3.4 Database Schema

The `DatabaseHelper` class manages the SQLite schema.  The primary table is
`files`, which stores metadata for all media:

| Column | Type | Description |
|--------|------|-------------|
| `_id` | INTEGER | Primary key |
| `_data` | TEXT | Absolute file path |
| `_display_name` | TEXT | User-visible filename |
| `_size` | INTEGER | File size in bytes |
| `mime_type` | TEXT | MIME type |
| `media_type` | INTEGER | 0=None, 1=Image, 2=Audio, 3=Video |
| `title` | TEXT | Media title |
| `artist` | TEXT | Artist name |
| `album` | TEXT | Album name |
| `duration` | INTEGER | Duration in ms (audio/video) |
| `width` | INTEGER | Image/video width |
| `height` | INTEGER | Image/video height |
| `date_added` | INTEGER | Insertion timestamp |
| `date_modified` | INTEGER | Modification timestamp |
| `date_taken` | INTEGER | Capture timestamp (EXIF) |
| `owner_package_name` | TEXT | Package that created the file |
| `volume_name` | TEXT | Volume name |
| `relative_path` | TEXT | Path relative to volume root |
| `is_pending` | INTEGER | 1 if file is still being written |
| `is_trashed` | INTEGER | 1 if file is in trash |
| `is_favorite` | INTEGER | 1 if user-marked favorite |
| `has_gain_map` | INTEGER | 1 if image has a gain map (`HAS_GAIN_MAP`, Android 17 QPR2) |

### 27.3.5 Media Scanning

The media scanner discovers files on storage, extracts metadata, and inserts
or updates rows in the `files` table.

```
packages/providers/MediaProvider/src/com/android/providers/media/scan/ModernMediaScanner.java
```

```java
// ModernMediaScanner.java (line 185)
public class ModernMediaScanner implements MediaScanner {
```

`ModernMediaScanner` replaced the legacy native scanner with a pure-Java
implementation.  The scanner operates in stages:

```mermaid
graph TD
    A["Scan Triggered"] --> B["Walk Directory Tree"]
    B --> C["For Each File:<br/>Check modification time"]
    C --> D{File changed?}
    D -- Yes --> E["Extract File Attributes<br/>(size, path, name)"]
    D -- No --> K["Skip"]
    E --> F["MediaMetadataRetriever<br/>(audio/video metadata)"]
    F --> G["ExifInterface<br/>(image metadata, GPS)"]
    G --> H["XmpInterface<br/>(XMP sidecar data)"]
    H --> I["Batch Insert/Update<br/>via ContentProviderOperation"]
    I --> J["Notify ContentObservers"]

    style A fill:#4da6e8,stroke:#333,color:#000
    style I fill:#4de84d,stroke:#333,color:#000
```

Scan reasons are encoded as integer constants, declared as bare interface
fields initialized from the statsd logging symbols:

```java
// packages/providers/MediaProvider/src/com/android/providers/media/scan/MediaScanner.java
int REASON_UNKNOWN = MEDIA_PROVIDER_SCAN_OCCURRED__REASON__UNKNOWN;
int REASON_MOUNTED = MEDIA_PROVIDER_SCAN_OCCURRED__REASON__MOUNTED;
int REASON_DEMAND = MEDIA_PROVIDER_SCAN_OCCURRED__REASON__DEMAND;   // explicit scan request
int REASON_IDLE = MEDIA_PROVIDER_SCAN_OCCURRED__REASON__IDLE;       // idle maintenance
```

The underlying values (0 through 3) come from the
`MediaProviderScanOccurred.Reason` enum in the statsd atom definitions
(`frameworks/proto_logging/stats/atoms.proto`).

The batch size for operations is 32 items:

```java
// ModernMediaScanner.java (line 209)
private static final int BATCH_SIZE = 32;
```

Metadata extraction follows a trust hierarchy: file attributes have the lowest
trust, then `MediaMetadataRetriever`, then `ExifInterface`, and finally
`XmpInterface` has the highest trust level.  Each layer can overwrite values
from the previous layer.

### 27.3.6 FUSE Integration

Since Android 11, MediaProvider integrates with a FUSE filesystem layer.
When apps access files through the filesystem (instead of content URIs),
the FUSE daemon intercepts the access and routes it through MediaProvider for
permission checking:

```
packages/providers/MediaProvider/src/com/android/providers/media/fuse/FuseDaemon.java
packages/providers/MediaProvider/src/com/android/providers/media/fuse/ExternalStorageServiceImpl.java
```

```mermaid
graph LR
    A["App opens<br/>/storage/emulated/0/DCIM/photo.jpg"] --> B["FUSE Daemon"]
    B --> C["MediaProvider<br/>permission check"]
    C --> D{Allowed?}
    D -- Yes --> E["Return file descriptor"]
    D -- No --> F["Return EACCES"]

    style B fill:#e8d44d,stroke:#333,color:#000
    style C fill:#4de84d,stroke:#333,color:#000
```

### 27.3.7 Scoped Storage and Access Patterns

MediaProvider enforces different access patterns depending on the calling app's
target SDK and permissions:

| Access Level | How Obtained | Scope |
|-------------|-------------|-------|
| Own files | No permission needed | Files where `owner_package_name` matches caller |
| `READ_MEDIA_IMAGES` | Runtime permission | All images |
| `READ_MEDIA_VIDEO` | Runtime permission | All video |
| `READ_MEDIA_AUDIO` | Runtime permission | All audio |
| `ACCESS_MEDIA_LOCATION` | Runtime permission | GPS data in EXIF |
| `MANAGE_EXTERNAL_STORAGE` | Special permission | All files (broad) |
| Photo Picker | User selection | Selected items only |

The `AccessChecker` class and `LocalCallingIdentity` encode these permission
states as bit flags:

```java
// packages/providers/MediaProvider/.../LocalCallingIdentity.java
public static final int PERMISSION_IS_SELF             = 1 << 0;
public static final int PERMISSION_IS_SHELL            = 1 << 1;
public static final int PERMISSION_IS_MANAGER          = 1 << 2;
public static final int PERMISSION_IS_REDACTION_NEEDED = 1 << 8;
public static final int PERMISSION_READ_VIDEO          = 1 << 17;
public static final int PERMISSION_READ_IMAGES         = 1 << 18;
public static final int PERMISSION_IS_SYSTEM_GALLERY   = 1 << 22;
```

### 27.3.8 Photo Picker

MediaProvider includes a Photo Picker from Android 13.  With it, users can
grant access to specific photos/videos without giving the app broad media
permissions:

```
packages/providers/MediaProvider/src/com/android/providers/media/photopicker/
```

Picker URIs use a different path segment:

```java
// LocalUriMatcher.java
static final int PICKER_ID = 901;
static final int PICKER_GET_CONTENT_ID = 906;
static final int PICKER_TRANSCODED_ID = 907;
static final int PICKER_INTERNAL_V2 = 908;
```

The picker can also surface items from cloud media providers (Google Photos,
etc.) through the `CloudMediaProviderContract`.

### 27.3.9 Transcoding

MediaProvider includes video transcoding support.  When an app that targets an
older SDK opens a HEVC video file, the provider can transparently transcode it
to AVC (H.264) for compatibility:

```
packages/providers/MediaProvider/src/com/android/providers/media/TranscodeHelper.java
packages/providers/MediaProvider/src/com/android/providers/media/TranscodeHelperImpl.java
```

Transcoding is handled transparently at the file descriptor level.  The
`FLAG_TRANSFORM_TRANSCODING` bit flag indicates that a file access requires
transcoding:

```java
// MediaProvider.java (line 429)
private static final int FLAG_TRANSFORM_TRANSCODING = 1 << 0;
```

### 27.3.10 Redacted URIs

For privacy, MediaProvider can issue redacted URIs that strip location metadata
(GPS coordinates) from images.  When an app without `ACCESS_MEDIA_LOCATION`
opens a photo, it receives a redacted file descriptor with EXIF location data
removed:

```java
// MediaProvider.java (line 432)
private static final int FLAG_TRANSFORM_REDACTION = 1 << 1;
```

Redacted URIs use a special synthetic path prefix and a unique hash-based
identifier:

```java
// packages/providers/MediaProvider/.../util/SyntheticPathUtils.java (line 45)
public static final String REDACTED_URI_ID_PREFIX = "RUID";
public static final int REDACTED_URI_ID_SIZE = 36;
```

### 27.3.11 Idle Maintenance

MediaProvider performs background maintenance during device idle periods.  The
`IdleService` handles tasks like:

- Re-scanning files whose metadata may be stale
- Cleaning up orphaned database rows (files that no longer exist on disk)
- Updating special format detection results
- Processing trash expiration (trashed files are auto-deleted after 30 days)

```java
// MediaProvider.java (line 485)
private static final int IDLE_MAINTENANCE_ROWS_LIMIT = 1000;
```

Maintenance operates in batches of 1,000 rows to avoid long-running operations
that could be interrupted.

### 27.3.12 The DatabaseHelper

`DatabaseHelper` extends `SQLiteOpenHelper` and manages schema creation and
upgrades for the two database instances MediaProvider creates: one for
`internal.db` and one for `external.db`:

```java
// packages/providers/MediaProvider/.../DatabaseHelper.java (line 110)
public class DatabaseHelper extends SQLiteOpenHelper implements AutoCloseable {
```

Key constants:

```java
static final String INTERNAL_DATABASE_NAME = "internal.db";
static final String EXTERNAL_DATABASE_NAME = "external.db";
```

The helper defines the `OnFilesChangeListener` and `OnLegacyMigrationListener`
callback interfaces. It holds listener instances that `MediaProvider`
supplies as anonymous implementations (`mFilesListener` and `MIGRATION_LISTENER`,
passed to the `DatabaseHelper` constructors). The helper coordinates with the
provider during schema changes and data migrations from older Android versions.

### 27.3.13 Backup and Recovery

MediaProvider includes a database backup and recovery mechanism. It stores
file-path-to-`BackupIdRow` mappings in per-volume LevelDB tables under
`/data/media/<user>/.transforms/recovery/`. It also backs up and recovers
`deleted_files` records per volume in LevelDB (`LEVELDB_DELETED_FILES_PREFIX`).
Filesystem extended attributes (xattrs) are used only for a few scalar counters
(the next owner ID, the last backed-up generation, and the public-volume
recovery flag). This makes sure that stable URIs survive database recreation
after a factory reset or device migration:

```
packages/providers/MediaProvider/src/com/android/providers/media/DatabaseBackupAndRecovery.java
packages/providers/MediaProvider/src/com/android/providers/media/stableuris/dao/BackupIdRow.java
```

### 27.3.14 The `_data` Column Deprecation

Historically, apps could read the `_data` column to get the absolute filesystem
path of a media file.  Starting with Android 11 (API 30), this column returns
a fake path under `/mnt/content/`. The framework intercepts this path
in-process and converts it back into a `content://` open (see Section 27.9.14):

```java
// ContentResolver.java (line 137 and line 149)
public static final boolean DEPRECATE_DATA_COLUMNS = true;
public static final String DEPRECATE_DATA_PREFIX = "/mnt/content/";
```

Apps should use `ContentResolver.openFileDescriptor()` or
`ContentResolver.openInputStream()` instead of reading the `_data` column.

---

## 27.4 ContactsProvider

### 27.4.1 Overview

The Contacts content provider manages all contact data on the device.  It is
one of the most complex providers. It implements a three-tier data model
(contacts, raw contacts, and data rows), automatic aggregation, sync adapter
integration, and enterprise contact access.

```
packages/providers/ContactsProvider/src/com/android/providers/contacts/ContactsProvider2.java
```

```java
// ContactsProvider2.java (line 253)
public class ContactsProvider2 extends AbstractContactsProvider
        implements OnAccountsUpdateListener {
```

### 27.4.2 The Three-Tier Data Model

```mermaid
graph TD
    subgraph "Aggregated Contacts"
        C1["Contact #1<br/>display_name='John Doe'"]
        C2["Contact #2<br/>display_name='Jane Smith'"]
    end

    subgraph "Raw Contacts (per-account)"
        R1["RawContact #1<br/>account=Google<br/>john@gmail.com"]
        R2["RawContact #2<br/>account=Exchange<br/>john@work.com"]
        R3["RawContact #3<br/>account=Google<br/>jane@gmail.com"]
    end

    subgraph "Data Rows (per-raw-contact)"
        D1["StructuredName<br/>John Doe"]
        D2["Phone<br/>555-1234"]
        D3["Email<br/>john@gmail.com"]
        D4["StructuredName<br/>John Doe"]
        D5["Phone<br/>555-5678"]
        D6["Email<br/>john@work.com"]
        D7["StructuredName<br/>Jane Smith"]
        D8["Email<br/>jane@gmail.com"]
    end

    C1 --> R1
    C1 --> R2
    C2 --> R3
    R1 --> D1
    R1 --> D2
    R1 --> D3
    R2 --> D4
    R2 --> D5
    R2 --> D6
    R3 --> D7
    R3 --> D8

    style C1 fill:#4da6e8,stroke:#333,color:#000
    style C2 fill:#4da6e8,stroke:#333,color:#000
    style R1 fill:#4de84d,stroke:#333,color:#000
    style R2 fill:#4de84d,stroke:#333,color:#000
    style R3 fill:#4de84d,stroke:#333,color:#000
```

The contract is defined in `android.provider.ContactsContract`:

| Table | URI | Description |
|-------|-----|-------------|
| `Contacts` | `content://com.android.contacts/contacts` | Aggregated contacts |
| `RawContacts` | `content://com.android.contacts/raw_contacts` | Per-account raw contacts |
| `Data` | `content://com.android.contacts/data` | Individual data items |

### 27.4.3 Data Row Types

Each data row has a `mimetype` column that determines its kind.  The
`DataRowHandler` hierarchy dispatches CRUD operations based on MIME type:

```
packages/providers/ContactsProvider/src/com/android/providers/contacts/
  DataRowHandlerForStructuredName.java
  DataRowHandlerForPhoneNumber.java
  DataRowHandlerForEmail.java
  DataRowHandlerForPhoto.java
  DataRowHandlerForOrganization.java
  DataRowHandlerForNickname.java
  DataRowHandlerForNote.java
  DataRowHandlerForStructuredPostal.java
  DataRowHandlerForGroupMembership.java
  DataRowHandlerForIdentity.java
  DataRowHandlerForIm.java
  DataRowHandlerForCustomMimetype.java
```

Each handler knows how to validate, normalize, and index its specific data
type.  For example, `DataRowHandlerForPhoneNumber` normalizes phone numbers
for consistent lookup.

### 27.4.4 Contact Aggregation

Aggregation is the process of merging raw contacts from different accounts
into unified contacts.  Two aggregator implementations exist:

```
packages/providers/ContactsProvider/src/com/android/providers/contacts/aggregation/
  AbstractContactAggregator.java     -- Base class
  ContactAggregator.java              -- Original algorithm (v4)
  ContactAggregator2.java             -- Newer algorithm (v5)
```

The aggregation algorithm:

```mermaid
flowchart TD
    A["New/Updated RawContact"] --> B["Compute Name Lookup Keys"]
    B --> C["Search for Matching Candidates"]
    C --> D["Score Each Candidate"]
    D --> E{Score > Threshold?}
    E -- Yes --> F["Merge into Existing Contact"]
    E -- No --> G["Create New Contact"]

    subgraph "Scoring Factors"
        H["Name Match"]
        I["Phone Number Match"]
        J["Email Match"]
        K["Identity Match"]
        L["Nickname Match"]
    end

    D --> H
    D --> I
    D --> J
    D --> K
    D --> L

    style A fill:#4da6e8,stroke:#333,color:#000
    style F fill:#4de84d,stroke:#333,color:#000
    style G fill:#e8d44d,stroke:#333,color:#000
```

The `ContactMatcher` utility class computes match scores between raw contacts.
Users can also manually control aggregation through
`AggregationExceptions` (keep-together / keep-apart).
In Android 17 QPR2, `AbstractContactAggregator` also propagates contact
`COLOR` and `COLOR_FLAGS` values from constituent raw contacts to the
aggregated `contacts` row (`AbstractContactAggregator.java:364-377, 1491-1497`).

### 27.4.5 URI Matching

ContactsProvider2 defines an extensive set of URI codes:

```java
// ContactsProvider2.java (line 353)
public static final int CONTACTS                    = 1000;
public static final int CONTACTS_ID                 = 1001;
public static final int CONTACTS_LOOKUP             = 1002;
public static final int CONTACTS_LOOKUP_ID          = 1003;
public static final int CONTACTS_ID_DATA            = 1004;
public static final int CONTACTS_FILTER             = 1005;

public static final int RAW_CONTACTS                = 2002;
public static final int RAW_CONTACTS_ID             = 2003;
public static final int RAW_CONTACTS_ID_DATA        = 2004;

public static final int DATA                        = 3000;
public static final int DATA_ID                     = 3001;
public static final int PHONES                      = 3002;
public static final int EMAILS                      = 3005;
public static final int POSTALS                     = 3009;
```

### 27.4.6 Contact Lookup Keys

Contacts are uniquely identified by lookup keys rather than row IDs, because
IDs can change during aggregation.  The lookup key encodes the constituent
raw contacts:

```
content://com.android.contacts/contacts/lookup/0n3A412B507430/5
                                                ^^^^^^^^^^^^^  ^
                                                lookup_key     contact_id (hint)
```

The `ContactLookupKey` class parses this key to locate the contact even after
re-aggregation.

### 27.4.7 Enterprise Contacts

`ContactsProvider2` supports cross-profile (work profile) contact lookup
through the `EnterpriseContactsCursorWrapper` and `EnterprisePolicyGuard`.
When querying `Contacts.ENTERPRISE_CONTENT_URI`, the provider transparently
queries the work profile's contacts provider and merges results.

### 27.4.8 Permissions

```java
// ContactsProvider2.java (line 256-257)
private static final String READ_PERMISSION = "android.permission.READ_CONTACTS";
private static final String WRITE_PERMISSION = "android.permission.WRITE_CONTACTS";
```

Additionally, the `android.contacts.permission.MANAGE_SIM_ACCOUNTS` and
`android.permission.SET_DEFAULT_ACCOUNT_FOR_CONTACTS` permissions control
SIM contact management and default account configuration.

In Android 17 QPR2, `ContactsProvider2` also supports programmatic permission
enforcement for `READ_CONTACTS` and `WRITE_CONTACTS`. When
`android.security.fix_wm_deadlock_in_content_uri_permission_apis` is enabled,
the manifest entry (`ContactsProvider/AndroidManifest.xml:78-97`) drops static
`android:readPermission` and `android:writePermission` attributes and sets
`android:forceUriPermissions="true"`. `ContactsProvider2.onCreate()` then calls
`setReadPermission()` and `setWritePermission()` programmatically
(`ContactsProvider2.java:1847-1850`). Its `enforceReadPermissionInner()` and
`enforceWritePermissionInner()` overrides (`ContactsProvider2.java:1767-1827`)
fall back to `android.permission.MANAGE_CONTACTS` when
`android.permission.flags.manage_contacts_permission_enabled` is also enabled.

### 27.4.9 The ContactsDatabaseHelper

The contacts database schema is one of the most complex in AOSP:

```
packages/providers/ContactsProvider/src/com/android/providers/contacts/ContactsDatabaseHelper.java
```

Key tables defined in `ContactsDatabaseHelper.Tables`:

| Table | Purpose |
|-------|---------|
| `contacts` | Aggregated contacts |
| `raw_contacts` | Per-account raw contacts |
| `data` | Data items (phone, email, etc.) |
| `mimetypes` | MIME type registry |
| `accounts` | Account name/type pairs |
| `name_lookup` | Normalized name indexes for aggregation |
| `phone_lookup` | Normalized phone number indexes |
| `groups` | Contact groups |
| `agg_exceptions` | Manual aggregation overrides |
| `settings` | Per-account settings |
| `directories` | Contact directories (GAL, etc.) |
| `search_index` | Full-text search index |
| `deleted_contacts` | Tombstones for sync |
| `presence` | IM presence status |
| `photo_files` | Photo file metadata |

Views defined in `ContactsDatabaseHelper.Views`:

| View | Purpose |
|------|---------|
| `view_contacts` | Denormalized contact view |
| `view_data` | Data joined with raw contacts and contacts |
| `view_raw_contacts` | Raw contacts with account info |
| `view_entities` | Entity view for sync |
| `view_stream_items` | Social stream data |

### 27.4.10 Search Index

`ContactsProvider2` maintains a full-text search index for fast contact lookup.
The `SearchIndexManager` populates the `search_index` table with tokenized
versions of all searchable contact data:

```
packages/providers/ContactsProvider/src/com/android/providers/contacts/SearchIndexManager.java
```

The search index supports both prefix matching (for real-time search-as-you-type)
and token matching.  The `FtsQueryBuilder` constructs SQLite FTS queries from
user input.

### 27.4.11 Directory Support

Contacts directories represent remote contact sources, such as a corporate
Global Address List (GAL).  A client enumerates the registered directories
from `Directory.CONTENT_URI`. It issues one query per directory (for example
against `Contacts.CONTENT_FILTER_URI` with `?directory=<id>` appended). The
provider forwards each such query to the single directory provider named by
that parameter. It returns that cursor unmerged:

```java
// ContactsProvider2.java
private ContactDirectoryManager mContactDirectoryManager;
```

The `ContactDirectoryManager` discovers directory providers by querying all
installed packages for providers that advertise directory support.

### 27.4.12 Sync Adapter Integration

Contacts supports the Android sync framework.  Sync adapters (e.g., Google
Contacts sync, Exchange ActiveSync) write to `RawContacts` and `Data` tables
with special permissions.  The `CALLER_IS_SYNCADAPTER` query parameter
modifies behavior:

- When set, new raw contacts skip the automatic group bookkeeping: the
  auto-add group membership and the favorites-group update on insert are not
  applied.  (Aggregation itself still runs -- it is controlled by
  `RawContacts.AGGREGATION_MODE`, not by this flag.)
- When set, deletes are hard deletes instead of soft deletes
- The `dirty` flag is not automatically set on mutations

This is indicated in URIs:

```
content://com.android.contacts/raw_contacts?caller_is_syncadapter=true
    &account_name=user@gmail.com&account_type=com.google
```

### 27.4.13 Profile Contact

A special "profile" contact represents the device owner.  It is stored
separately and has its own `ProfileProvider` (internally part of
`ContactsProvider2`).  Profile URIs use a different path:

```
content://com.android.contacts/profile
content://com.android.contacts/profile/raw_contacts
content://com.android.contacts/profile/data
```

The `ProfileAggregator` handles aggregation for profile contacts separately
from regular contacts.

### 27.4.14 VCard Export

`ContactsProvider2` supports exporting contacts as vCards through the
`openAssetFile()` method.  When an app opens a contact URI with the
`text/x-vcard` MIME type, the provider serializes the contact using the
`VCardComposer`:

```java
// ContactsProvider2.java imports
import com.android.vcard.VCardComposer;
import com.android.vcard.VCardConfig;
```

Section 27.15.3 examines the shared `frameworks/opt/vcard/` library behind this
export path and Bluetooth PBAP sync.

### 27.4.15 The Contacts Picker (Android 17)

Reading contacts has historically meant holding `READ_CONTACTS`, which grants an
app the whole address book even when it needs one phone number. Android 17 adds
a picker that returns only the contact data the user selects, with no contacts
permission for the calling app. The contract lives in the framework at
`frameworks/base/core/java/android/provider/ContactsPickerSessionContract.java`
and the picker itself is a new system app at `packages/apps/ContactsPicker`. The
whole API is gated on the `enable_system_contacts_picker` flag (`@FlaggedApi`).

An app starts the picker with `startActivityForResult()` on the
`ACTION_PICK_CONTACTS` action
(`"android.provider.action.PICK_CONTACTS"`, line 106 of the contract). The
required `EXTRA_PICK_CONTACTS_REQUESTED_DATA_FIELDS` extra lists the MIME types
the app wants (phone, email, postal, and so on, drawn from
`ContactsContract.CommonDataKinds`). The picker both filters the list to
contacts that have one of those fields and limits the returned columns to those
fields. `EXTRA_PICK_CONTACTS_MATCH_ALL_DATA_FIELDS`,
`EXTRA_PICK_CONTACTS_SELECTION_LIMIT` (default 50, max 100), and the standard
`EXTRA_ALLOW_MULTIPLE` tune the selection. Only a system app resolves this
action; the docstring notes that third-party handlers are ignored.

The result is not the contact data itself but a one-time pointer to it. On
selection, the picker app resolves the chosen rows. Under the original Android 17
manifest entry, the picker held `READ_CONTACTS`. In Android 17 QPR2,
`ContactsPicker` (`minSdkVersion` and `targetSdkVersion` 37) switches to
`MANAGE_CONTACTS` and keeps `READ_CONTACTS` only when
`!android.security.fix_wm_deadlock_in_content_uri_permission_apis`
(`packages/apps/ContactsPicker/AndroidManifest.xml:46-49`). It inserts a
session into `ContactsPickerSessionProvider`
(`packages/apps/ContactsPicker` writes through the provider at
`packages/providers/ContactsProvider/src/com/android/providers/contacts/picker/ContactsPickerSessionProvider.java`).
That provider stores the selected `ContactsContract.Data` row IDs and the
requesting app's UID, then returns a session URI of the form
`content://com.android.contacts.picker.sessions/sessions/<session_id>`.

The session URI travels back to the caller in the result `Intent`. This
result carries `FLAG_GRANT_READ_URI_PERMISSION`, so the caller gets temporary
read access to exactly that URI and nothing else. A query on the session URI
projects rows out of the `ContactsContract.Data` table for the selected fields.
A query that passes a selection or selection arguments throws
`UnsupportedOperationException`, because the user has already made the
selection. Writing the session row is itself protected by the
`signature|privileged` permission `MANAGE_CONTACTS_PICKER_SESSION`, so only the
picker can create a session on a requester's behalf.

The following diagram shows the session handoff between the three processes.

```mermaid
sequenceDiagram
    participant App as "Calling app (no READ_CONTACTS)"
    participant Picker as "ContactsPicker (system app)"
    participant Provider as "ContactsPickerSessionProvider"
    App->>Picker: "startActivityForResult(ACTION_PICK_CONTACTS, requested fields)"
    Note over Picker: "User selects contacts"
    Picker->>Provider: "insert(selected Data row IDs, requester UID)"
    Provider-->>Picker: "session URI"
    Picker-->>App: "RESULT_OK + session URI<br/>(FLAG_GRANT_READ_URI_PERMISSION)"
    App->>Provider: "query(session URI, projection)"
    Provider-->>App: "Cursor over selected ContactsContract.Data rows"
```

Sessions are short-lived. `ContactsPickerSessionProvider` schedules a daily
`ContactsPickerJobService` cleanup that deletes sessions older than 24 hours.
An insert prunes the oldest rows once the table reaches `MAX_SESSION_COUNT`
(5000).

Backward compatibility runs through the same picker app. Its
`AndroidManifest.xml` registers intent filters for both `ACTION_PICK_CONTACTS`
and the legacy `Intent.ACTION_PICK`. `ContactsPickerAction`
(`packages/apps/ContactsPicker/src/com/android/contactspicker/config/ContactsPickerAction.kt`)
records which action launched it. In Android 17 QPR2, `ACTION_PICK_CONTACTS`
is handled internally even for callers with `targetSdk < 37`, while
`ContactsPickerActivity` calls `window.setHideOverlayWindows(true)` (with
`HIDE_OVERLAY_WINDOWS`) to block tapjacking (`ContactsPickerActivity.kt:65`,
`ContactsViewModel.kt:289-298`).

For a legacy `ACTION_PICK` from callers targeting SDK 37+, the picker returns
the old result format (one or more contact content URIs). For older callers,
it forwards the intent via `startActivityAsCaller()`
(`ContactsPickerActivity.kt:196, 290`). For `ACTION_PICK_CONTACTS`, it returns
the single session URI described above. An existing app that already uses
`ACTION_PICK` keeps working unchanged and is served by the same UI or forwarded
chooser flow.

---

## 27.5 CalendarProvider

### 27.5.1 Overview

`CalendarProvider2` manages calendar events, attendees, reminders, and
recurring event instances.

```
packages/providers/CalendarProvider/src/com/android/providers/calendar/CalendarProvider2.java
```

```java
// CalendarProvider2.java (line 104)
public class CalendarProvider2 extends SQLiteContentProvider
        implements OnAccountsUpdateListener {
```

Note that `CalendarProvider2` extends `SQLiteContentProvider`, a convenience
base class that wraps operations in SQLite transactions automatically.

### 27.5.2 Calendar Data Model

```mermaid
erDiagram
    Calendars ||--o{ Events : "has"
    Events ||--o{ Attendees : "has"
    Events ||--o{ Reminders : "has"
    Events ||--o{ Instances : "expanded to"
    Calendars ||--o{ Colors : "uses"
    Events ||--o{ CalendarAlerts : "triggers"

    Calendars {
        int _id PK
        string account_name
        string account_type
        string name
        int color
        int visible
    }

    Events {
        int _id PK
        int calendar_id FK
        string title
        long dtstart
        long dtend
        string rrule
        string rdate
        string duration
        int allDay
    }

    Instances {
        int event_id FK
        long begin
        long end
        int startDay
        int endDay
    }

    Attendees {
        int event_id FK
        string attendeeName
        string attendeeEmail
        int attendeeStatus
    }

    Reminders {
        int event_id FK
        int minutes
        int method
    }
```

### 27.5.3 Content URIs

The contract is defined in `android.provider.CalendarContract`:

| URI | Description |
|-----|-------------|
| `content://com.android.calendar/calendars` | Calendar accounts |
| `content://com.android.calendar/events` | Calendar events |
| `content://com.android.calendar/instances/when/<start>/<end>` | Expanded instances in range |
| `content://com.android.calendar/attendees` | Event attendees |
| `content://com.android.calendar/reminders` | Event reminders |
| `content://com.android.calendar/calendar_alerts` | Triggered alerts |
| `content://com.android.calendar/colors` | Calendar/event colors |
| `content://com.android.calendar/syncstate` | Sync adapter state |

### 27.5.4 Recurrence Expansion

One of CalendarProvider's most complex responsibilities is expanding recurring
events (iCalendar RRULE/RDATE) into concrete instances.  The
`CalendarInstancesHelper` class computes the expansion window and generates
rows in the `Instances` table:

```java
// CalendarProvider2.java
private CalendarInstancesHelper mInstancesHelper;
```

The expansion relies on the `calendarcommon2` library:

```java
// Imports in CalendarProvider2.java
import com.android.calendarcommon2.EventRecurrence;
import com.android.calendarcommon2.RecurrenceProcessor;
import com.android.calendarcommon2.RecurrenceSet;
```

When a query hits the `Instances` URI, CalendarProvider checks whether the
expansion window covers the requested time range, expanding further if needed.

### 27.5.5 Alarm Management

`CalendarAlarmManager` schedules Android alarms for event reminders.  When an
event's reminder time arrives, the alarm fires, and `CalendarProvider` writes
an entry to the `CalendarAlerts` table, which in turn triggers a notification.

### 27.5.6 Cross-Profile Calendar

The `CrossProfileCalendarHelper` enables managed profiles (work profiles) to
share calendar data with the personal profile, subject to enterprise policy:

```java
// CalendarProvider2.java (line 200)
protected CrossProfileCalendarHelper mCrossProfileCalendarHelper;
```

### 27.5.7 Permissions

Calendar data is protected by:

```
android.permission.READ_CALENDAR
android.permission.WRITE_CALENDAR
```

### 27.5.8 CalendarDatabaseHelper

The calendar database schema includes the following tables:

```
packages/providers/CalendarProvider/src/com/android/providers/calendar/CalendarDatabaseHelper.java
```

| Table (from CalendarDatabaseHelper.Tables) | Purpose |
|--------------------------------------------|---------|
| `Calendars` | Calendar accounts |
| `Events` | Event definitions |
| `Instances` | Expanded event instances |
| `Attendees` | Event attendees |
| `Reminders` | Event reminders |
| `CalendarAlerts` | Triggered calendar alerts |
| `Colors` | Calendar and event colors |
| `ExtendedProperties` | Sync adapter extensions |
| `EventsRawTimes` | Raw time values for events |
| `CalendarCache` | Cached timezone data |
| `_sync_state` | Sync adapter state (with `_sync_state_metadata` as companion) |

Views provide pre-joined data:

| View (from CalendarDatabaseHelper.Views) | Contents |
|------------------------------------------|----------|
| `view_events` | Events joined with Calendars |

### 27.5.9 Instance Expansion Details

The instance expansion algorithm is critical for recurring events.  Consider
a weekly meeting that repeats every Monday from January to December.  Rather
than storing 52 separate events, the calendar stores one event with an RRULE:

```
RRULE:FREQ=WEEKLY;BYDAY=MO;UNTIL=20261231T235959Z
```

A client can query the `Instances` table for a time range (say, March 2026).
The `CalendarInstancesHelper` then computes which occurrences of the recurring
event fall within that range. It uses the `RecurrenceProcessor` for this:

```mermaid
sequenceDiagram
    participant App as Calendar App
    participant CP2 as CalendarProvider2
    participant CIH as CalendarInstancesHelper
    participant RP as RecurrenceProcessor

    App->>CP2: query(instances/when/<start>/<end>)
    CP2->>CIH: Is expansion range sufficient?
    alt Range needs expansion
        CIH->>CIH: Query all recurring events
        loop For each recurring event
            CIH->>RP: expand(rrule, dtstart, range)
            RP-->>CIH: List of instance times
            CIH->>CIH: Insert into Instances table
        end
    end
    CP2->>CP2: Query Instances table with JOIN to Events
    CP2-->>App: Cursor with expanded instances
```

The expansion maintains a cached window.  If a query falls within the already-
expanded window, no new expansion is needed.  The minimum expansion span is
two months:

```java
// CalendarProvider2.java (line 275)
private static final long MINIMUM_EXPANSION_SPAN =
        2L * 31 * 24 * 60 * 60 * 1000;
```

### 27.5.10 CalendarContract URI Matching

`CalendarProvider2` uses an extensive `UriMatcher`.  Selected URI patterns and
their match codes:

```java
// CalendarProvider2.java (line 4893)
private static final int EVENTS                       = 1;
private static final int EVENTS_ID                    = 2;
private static final int INSTANCES                    = 3;
private static final int CALENDARS                    = 4;
private static final int CALENDARS_ID                 = 5;
private static final int ATTENDEES                    = 6;
private static final int ATTENDEES_ID                 = 7;
private static final int REMINDERS                    = 8;
private static final int REMINDERS_ID                 = 9;
private static final int EXTENDED_PROPERTIES          = 10;
private static final int CALENDAR_ALERTS              = 12;
private static final int CALENDAR_ALERTS_ID           = 13;
private static final int INSTANCES_BY_DAY             = 15;
private static final int SYNCSTATE                    = 16;
// ...
private static final int COLORS                       = 32;
```

### 27.5.11 Event Mutation Tracking

CalendarProvider tracks mutations for sync purposes.  When an event is modified,
the provider marks it as dirty and records which sync adapter last mutated it:

```java
// CalendarProvider2.java (line 213)
private static final String SQL_UPDATE_EVENT_SET_DIRTY_AND_MUTATORS = "UPDATE " +
        Tables.EVENTS + " SET " +
        Events.DIRTY + "=1," +
        Events.MUTATORS + "=? " +
        " WHERE " + Events._ID + "=?";
```

The `MUTATORS` column allows sync adapters to filter out changes they
themselves made, preventing infinite sync loops.

### 27.5.12 Search

CalendarProvider supports full-text search across event titles, descriptions,
locations, and attendee names/emails.  The search query is tokenized and
each token is matched against these fields:

```java
// CalendarProvider2.java (line 366)
private static final String[] SEARCH_COLUMNS = new String[] {
    CalendarContract.Events.TITLE,
    CalendarContract.Events.DESCRIPTION,
    CalendarContract.Events.EVENT_LOCATION,
    ATTENDEES_EMAIL_CONCAT,
    ATTENDEES_NAME_CONCAT
};
```

The search uses SQL `LIKE` with a custom escape character (`#`) to handle
special characters in queries:

```java
// CalendarProvider2.java (line 342)
private static final String SEARCH_ESCAPE_CHAR = "#";
// (line 349)
private static final Pattern SEARCH_ESCAPE_PATTERN =
    Pattern.compile("([%_" + SEARCH_ESCAPE_CHAR + "])");
```

---

## 27.6 SettingsProvider

### 27.6.1 Overview

`SettingsProvider` is unlike other content providers.  It does not use SQLite
for its primary data path (though a legacy migration path exists).  Instead,
it stores settings as XML files in the device's system directory, managed by
the `SettingsState` class.

```
frameworks/base/packages/SettingsProvider/src/com/android/providers/settings/SettingsProvider.java
```

```java
// SettingsProvider.java (line 202)
public class SettingsProvider extends ContentProvider {
```

### 27.6.2 The Three Settings Namespaces

Settings are divided into three namespaces with different security levels:

```mermaid
graph TD
    subgraph "Settings Namespaces"
        A["Settings.System<br/>(dangerous permission)<br/>Per-user, per-device"]
        B["Settings.Secure<br/>(signature permission)<br/>Per-user, per-device"]
        C["Settings.Global<br/>(signature permission)<br/>Shared across users"]
    end

    subgraph "Storage"
        D["settings_system.xml<br/>/data/system/users/{user_id}/"]
        E["settings_secure.xml<br/>/data/system/users/{user_id}/"]
        F["settings_global.xml<br/>/data/system/users/0/"]
    end

    A --> D
    B --> E
    C --> F

    style A fill:#4de84d,stroke:#333,color:#000
    style B fill:#4da6e8,stroke:#333,color:#000
    style C fill:#e87d4d,stroke:#333,color:#000
```

| Namespace | Permission Level | Per-User? | Typical Settings |
|-----------|-----------------|-----------|-----------------|
| `System` | Dangerous (`WRITE_SETTINGS`) | Yes | Screen brightness, font size, ringtone |
| `Secure` | Signature | Yes | Default input method, accessibility settings |
| `Global` | Signature | No (shared) | ADB enabled, device provisioned, airplane mode |

Additionally, two internal namespaces exist:

```java
// SettingsProvider.java (lines 209-213)
public static final String TABLE_SYSTEM = "system";
public static final String TABLE_SECURE = "secure";
public static final String TABLE_GLOBAL = "global";
public static final String TABLE_SSAID  = "ssaid";   // Android ID per app
public static final String TABLE_CONFIG = "config";   // DeviceConfig flags
```

### 27.6.3 The call() Method Optimization

`SettingsProvider` routes all reads and writes through the `call()` method
rather than through `query()`/`insert()`/`update()`.  This is a significant
performance optimization because `call()` avoids the overhead of cursor
creation and Binder marshaling of result sets:

```java
// SettingsProvider.java (line 469)
@Override
public Bundle call(String method, String name, Bundle args) {
    final int requestingUserId = getRequestingUserId(args);
    final int callingDeviceId = getDeviceId();
    switch (method) {
        case Settings.CALL_METHOD_GET_CONFIG -> {
            Setting setting = getConfigSetting(name);
            return packageValueForCallResult(...);
        }
        case Settings.CALL_METHOD_GET_GLOBAL -> {
            Setting setting = getGlobalSetting(name);
            return packageValueForCallResult(...);
        }
        case Settings.CALL_METHOD_GET_SECURE -> {
            Setting setting = getSecureSetting(name, requestingUserId, callingDeviceId);
            // ...
        }
        case Settings.CALL_METHOD_GET_SYSTEM -> {
            Setting setting = getSystemSetting(name, requestingUserId, callingDeviceId);
            // ...
        }
        case Settings.CALL_METHOD_PUT_GLOBAL -> { /* ... */ }
        case Settings.CALL_METHOD_PUT_SECURE -> { /* ... */ }
        case Settings.CALL_METHOD_PUT_SYSTEM -> { /* ... */ }
        // ... RESET, SET_ALL, etc.
    }
}
```

On the client side, `Settings.System.getString()`, `Settings.Secure.getInt()`,
etc., all call through `ContentResolver.call()` with the appropriate method
name, completely bypassing the query/cursor path.

### 27.6.4 Generation Tracking

SettingsProvider implements a generation-based caching protocol.  Each setting
namespace has a generation counter that increments on every mutation.  Clients
(via the `Settings` class) cache values locally and only re-fetch when the
generation changes:

```
frameworks/base/packages/SettingsProvider/src/com/android/providers/settings/GenerationRegistry.java
```

This means that reading a setting that has not changed since the last read
requires zero IPC calls.  The generation index is exposed to clients through
a shared-memory `MemoryIntArray`. A client can poll the current generation
without any Binder round-trip. Only a generation mismatch forces a `call()`.

### 27.6.5 Settings Moved Between Namespaces

Over Android's history, settings have been moved between namespaces.  The
provider maintains migration tables:

```java
// SettingsProvider.java (lines 306-330)
static final Set<String> sSecureMovedToGlobalSettings = new ArraySet<>();
static final Set<String> sSystemMovedToGlobalSettings = new ArraySet<>();
static final Set<String> sSystemMovedToSecureSettings = new ArraySet<>();
static final Set<String> sGlobalMovedToSecureSettings = new ArraySet<>();
static final Set<String> sGlobalMovedToSystemSettings = new ArraySet<>();
```

When a client queries a setting in the wrong namespace, the provider
transparently redirects to the correct one.

### 27.6.6 Validation

Apps that target API 23 (Marshmallow) and above cannot add arbitrary keys to
the System namespace -- the provider throws `IllegalArgumentException`. Apps
that target API 22 or lower only get a logged warning.  The provider also
validates values against a set of registered validators:

```
frameworks/base/packages/SettingsProvider/src/android/provider/settings/validators/
  SystemSettingsValidators.java
  SecureSettingsValidators.java
  GlobalSettingsValidators.java
  Validator.java
  InclusiveIntegerRangeValidator.java
  InclusiveFloatRangeValidator.java
  DiscreteValueValidator.java
  ComponentNameListValidator.java
```

### 27.6.7 System Services

SettingsProvider also registers two system services:

```java
// SettingsProvider.java (lines 463-464)
ServiceManager.addService("settings", new SettingsService(this));
ServiceManager.addService("device_config", new DeviceConfigService(this));
```

The `device_config` service exposes the `TABLE_CONFIG` namespace, used by
feature flags and server-pushed configuration.

### 27.6.8 Virtual Device Support (Device-Aware Settings)

SettingsProvider supports per-virtual-device settings overrides, a feature
made device-aware in the Android 17 timeframe.  Every entry into `call()`
captures both the requesting user and the calling device:

```java
// SettingsProvider.java (lines 470-471)
final int requestingUserId = getRequestingUserId(args);
final int callingDeviceId = getDeviceId();
```

When the calling context has a virtual device (for example a
companion display or a remote-display session), the provider first looks up a
device-specific value. Then it falls back to the default device's setting if the
virtual device has no override:

```java
// SettingsProvider.java (lines 491-494)
if (callingDeviceId != Context.DEVICE_ID_DEFAULT
        && (setting == null || setting.isNull())) {
    setting = getSecureSetting(name, requestingUserId, Context.DEVICE_ID_DEFAULT);
}
```

Two important constraints follow from how the device ID participates in the
setting key (Section 27.6.10):

1. Device-aware overrides apply only to the `Secure` and `System` namespaces.
   `Global`, `config`, and `ssaid` settings are never device-scoped.
2. Virtual-device overrides are intentionally *not* persisted to XML.  Virtual
   devices are ephemeral, so `system_server` keeps device-specific values in
   memory only and lets them disappear when the virtual device goes away.

### 27.6.9 The SettingsState Class

Each settings namespace is backed by a `SettingsState` instance that handles
in-memory storage and XML persistence:

```
frameworks/base/packages/SettingsProvider/src/com/android/providers/settings/SettingsState.java
```

```java
// SettingsState.java (line 99)
public class SettingsState {
```

`SettingsState` stores settings in an `ArrayMap<String, Setting>` (`mSettings`) in memory.
Each `Setting` encapsulates the name, value, default value, package name, tag,
and whether it is preserved during restore.

The persistence model is write-behind: mutations are recorded in memory
immediately and asynchronously flushed to XML.  However, for critical settings
(like `DEVICE_PROVISIONED`), writes are synchronous:

```java
// SettingsProvider.java (line 294)
private static final Set<String> CRITICAL_GLOBAL_SETTINGS = new ArraySet<>();
static {
    CRITICAL_GLOBAL_SETTINGS.add(Settings.Global.DEVICE_PROVISIONED);
}

private static final Set<String> CRITICAL_SECURE_SETTINGS = new ArraySet<>();
static {
    CRITICAL_SECURE_SETTINGS.add(Settings.Secure.USER_SETUP_COMPLETE);
}
```

### 27.6.10 Settings Key Derivation

Settings are identified by a composite key that includes the settings type,
user ID, and device ID:

```java
// SettingsState.java (line 284)
public static long makeKey(int type, int userId, int deviceId) { ... }
public static boolean isGlobalSettingsKey(long key) { ... }
public static boolean isSecureSettingsKey(long key) { ... }
public static boolean isSystemSettingsKey(long key) { ... }
public static boolean isConfigSettingsKey(long key) { ... }
```

The composite key is a `long` because it packs the settings type, user ID,
and device ID into a single value.

This allows the same `SettingsRegistry` to manage settings for all users and
virtual devices through a unified key space.

### 27.6.11 The SettingsRegistry

The `SettingsRegistry` (an inner class of `SettingsProvider`) manages all
`SettingsState` instances.  It handles:

- Creating settings states for new users and devices
- Migration of legacy (SQLite-based) settings to the XML format
- Ensuring settings directories exist
- Managing backup and restore of settings

```java
// SettingsProvider.java
@GuardedBy("mLock")
private SettingsRegistry mSettingsRegistry;
```

### 27.6.12 DeviceConfig (Config Namespace)

The `TABLE_CONFIG` namespace powers `android.provider.DeviceConfig`, which
provides server-pushed feature flags and experiment configuration.  This
namespace is not directly accessible to apps; only system components and
the server push mechanism can read/write it.

Sync modes for DeviceConfig:

```java
// SettingsProvider.java (line 543)
case Settings.CALL_METHOD_SET_SYNC_DISABLED_MODE_CONFIG -> {
    final int mode = getSyncDisabledMode(args);
    setSyncDisabledModeConfig(mode);
}
```

The three sync modes are:

- `SYNC_DISABLED_MODE_NONE` -- Normal operation
- `SYNC_DISABLED_MODE_UNTIL_REBOOT` -- Disabled until next reboot
- `SYNC_DISABLED_MODE_PERSISTENT` -- Disabled persistently

### 27.6.13 Settings Fallback Files

SettingsProvider creates fallback copies of settings files for crash recovery:

```java
// SettingsProvider.java (line 269)
public static final int WRITE_FALLBACK_SETTINGS_FILES_JOB_ID = 1;
public static final long ONE_DAY_INTERVAL_MILLIS = 24 * 60 * 60 * 1000L;
```

The `WriteFallbackSettingsFilesJobService` runs daily and copies the current
settings files to fallback locations.  If a settings file becomes corrupted,
the system can recover from the fallback.

### 27.6.14 Instant App Settings

Instant Apps (apps that run without installation) have restricted access to
settings.  Only an allowlisted subset of settings is readable:

```java
// SettingsProvider.java (lines 274-276)
private static final Set<String> OVERLAY_ALLOWED_GLOBAL_INSTANT_APP_SETTINGS = new ArraySet<>();
private static final Set<String> OVERLAY_ALLOWED_SYSTEM_INSTANT_APP_SETTINGS = new ArraySet<>();
private static final Set<String> OVERLAY_ALLOWED_SECURE_INSTANT_APP_SETTINGS = new ArraySet<>();
```

These allowlists are populated from overlay-configurable resource arrays.

---

## 27.7 DocumentsProvider and the Storage Access Framework

### 27.7.1 Overview

The Storage Access Framework (SAF), introduced in Android 4.4, provides a
unified API to access documents from any source.  A source can be local
storage, a cloud drive, a USB device, or a network share.  At its center is
`DocumentsProvider`, an abstract subclass of `ContentProvider`:

```
frameworks/base/core/java/android/provider/DocumentsProvider.java
frameworks/base/core/java/android/provider/DocumentsContract.java
```

```java
// DocumentsProvider.java (line 150)
public abstract class DocumentsProvider extends ContentProvider {
```

### 27.7.2 URI Structure

DocumentsProvider uses a hierarchical URI scheme:

```
content://<authority>/root                          -- All roots
content://<authority>/root/<rootId>                  -- Single root
content://<authority>/root/<rootId>/recent           -- Recent documents
content://<authority>/root/<rootId>/search           -- Search results
content://<authority>/document/<documentId>          -- Single document
content://<authority>/document/<documentId>/children -- Children of a directory
content://<authority>/tree/<treeId>/document/<docId> -- Document within a tree
```

These patterns are registered in `registerAuthority()`:

```java
// DocumentsProvider.java (line 199)
private void registerAuthority(String authority) {
    mAuthority = authority;
    mMatcher = new UriMatcher(UriMatcher.NO_MATCH);
    mMatcher.addURI(mAuthority, "root",                    MATCH_ROOTS);
    mMatcher.addURI(mAuthority, "root/*",                  MATCH_ROOT);
    mMatcher.addURI(mAuthority, "root/*/recent",           MATCH_RECENT);
    mMatcher.addURI(mAuthority, "root/*/search",           MATCH_SEARCH);
    mMatcher.addURI(mAuthority, "root/*/trash",            MATCH_TRASH);
    mMatcher.addURI(mAuthority, "document/*",              MATCH_DOCUMENT);
    mMatcher.addURI(mAuthority, "document/*/children",     MATCH_CHILDREN);
    mMatcher.addURI(mAuthority, "tree/*/document/*",       MATCH_DOCUMENT_TREE);
    mMatcher.addURI(mAuthority, "tree/*/document/*/children", MATCH_CHILDREN_TREE);
}
```

### 27.7.3 Roots and Documents

The SAF model has two main concepts:

**Roots** represent top-level entry points (an SD card, a Google Drive account,
a Downloads folder):

```java
// DocumentsContract.Root columns
Root.COLUMN_ROOT_ID       // Unique ID for this root
Root.COLUMN_FLAGS         // Capabilities (create, search, etc.)
Root.COLUMN_ICON          // Root icon resource
Root.COLUMN_TITLE         // Display title
Root.COLUMN_SUMMARY       // One-line summary
Root.COLUMN_DOCUMENT_ID   // ID of the root directory document
Root.COLUMN_AVAILABLE_BYTES // Free space
```

**Documents** are either files (with a specific MIME type) or directories
(with MIME type `Document.MIME_TYPE_DIR`):

```java
// DocumentsContract.Document columns
Document.COLUMN_DOCUMENT_ID  // Stable unique ID
Document.COLUMN_MIME_TYPE    // MIME type or vnd.android.document/directory
Document.COLUMN_DISPLAY_NAME // User-visible name
Document.COLUMN_FLAGS        // Capabilities per-document
Document.COLUMN_SIZE         // File size
Document.COLUMN_LAST_MODIFIED // Modification timestamp
```

### 27.7.4 Security Model

DocumentsProvider enforces a strict security model:

1. The provider must require `android.permission.MANAGE_DOCUMENTS`:

```java
// DocumentsProvider.java (line 173, check at lines 183-185)
@Override
public void attachInfo(Context context, ProviderInfo info) {
    // ...
    if (!android.Manifest.permission.MANAGE_DOCUMENTS.equals(info.readPermission)
            || !android.Manifest.permission.MANAGE_DOCUMENTS.equals(info.writePermission)) {
        throw new SecurityException("Provider must be protected by MANAGE_DOCUMENTS");
    }
    // ...
}
```

2. Apps cannot query the provider directly.  They must use intents:
   - `Intent.ACTION_OPEN_DOCUMENT` -- Pick an existing document
   - `Intent.ACTION_CREATE_DOCUMENT` -- Create a new document
   - `Intent.ACTION_OPEN_DOCUMENT_TREE` -- Pick a directory

3. The system's document picker UI (DocumentsUI) holds `MANAGE_DOCUMENTS`
   and mediates all access.  It grants narrow URI permissions to the
   requesting app.

### 27.7.5 Tree URIs

`ACTION_OPEN_DOCUMENT_TREE` grants access to an entire directory subtree.  The
resulting tree URI allows the app to enumerate, read, write, and create
documents within the tree:

```java
// DocumentsProvider.java (line 227)
public boolean isChildDocument(String parentDocumentId, String documentId) {
    return false;  // Subclasses must implement for tree access
}
```

The `enforceTree()` method validates that document URIs accessed through a
tree grant are actually descendants of the granted tree root.

### 27.7.6 Abstract Methods

Subclasses of `DocumentsProvider` must implement the four abstract methods:

| Method | Purpose |
|--------|---------|
| `queryRoots()` | Return all available roots |
| `queryDocument()` | Return metadata for a single document |
| `queryChildDocuments()` | List children of a directory |
| `openDocument()` | Return a `ParcelFileDescriptor` for reading/writing |

Optional methods -- concrete in the base class, throwing
`UnsupportedOperationException` by default -- include `createDocument()`,
`deleteDocument()`, `renameDocument()`, `trashDocument()`,
`restoreDocumentFromTrash()`, and `findDocumentPath()`.

### 27.7.7 Built-in DocumentsProviders

AOSP ships with several DocumentsProvider implementations:

- **ExternalStorageProvider** -- Exposes `/storage/*` volumes
- **MediaDocumentsProvider** -- Exposes media files categorized by type
  (images, videos, audio)
- **DownloadStorageProvider** -- Exposes downloaded files (extending
  `com.android.internal.content.FileSystemProvider` at
  `frameworks/base/core/java/com/android/internal/content/storage/FileSystemProvider.java:98`
  in Android 17 QPR2 after removing `@Hide` `DocumentsContract` callsites)

```
packages/providers/MediaProvider/src/com/android/providers/media/MediaDocumentsProvider.java
```

```mermaid
graph TD
    subgraph "Storage Access Framework"
        A["DocumentsUI<br/>(system picker)"]
    end

    subgraph "Document Providers"
        B["ExternalStorageProvider<br/>Local files"]
        C["MediaDocumentsProvider<br/>Media collections"]
        D["DownloadStorageProvider<br/>Downloads"]
        E["Cloud Provider<br/>(3rd party)"]
    end

    A --> B
    A --> C
    A --> D
    A --> E

    style A fill:#4da6e8,stroke:#333,color:#000
    style B fill:#4de84d,stroke:#333,color:#000
    style C fill:#4de84d,stroke:#333,color:#000
    style D fill:#4de84d,stroke:#333,color:#000
    style E fill:#e8d44d,stroke:#333,color:#000
```

### 27.7.8 Document Capabilities (Flags)

Each document advertises its capabilities through flags:

```java
// DocumentsContract.Document
public static final int FLAG_SUPPORTS_THUMBNAIL    = 1;
public static final int FLAG_SUPPORTS_WRITE        = 1 << 1;
public static final int FLAG_SUPPORTS_DELETE        = 1 << 2;
public static final int FLAG_DIR_SUPPORTS_CREATE    = 1 << 3;
public static final int FLAG_DIR_PREFERS_GRID       = 1 << 4;
public static final int FLAG_DIR_PREFERS_LAST_MODIFIED = 1 << 5;
public static final int FLAG_SUPPORTS_RENAME        = 1 << 6;
public static final int FLAG_SUPPORTS_COPY          = 1 << 7;
public static final int FLAG_SUPPORTS_MOVE          = 1 << 8;
public static final int FLAG_VIRTUAL_DOCUMENT       = 1 << 9;
public static final int FLAG_SUPPORTS_REMOVE        = 1 << 10;
public static final int FLAG_SUPPORTS_SETTINGS      = 1 << 11;
```

Root capabilities use their own set of flags:

```java
// DocumentsContract.Root
public static final int FLAG_SUPPORTS_CREATE  = 1;
public static final int FLAG_LOCAL_ONLY       = 1 << 1;
public static final int FLAG_SUPPORTS_RECENTS = 1 << 2;
public static final int FLAG_SUPPORTS_SEARCH  = 1 << 3;
public static final int FLAG_SUPPORTS_IS_CHILD = 1 << 4;
public static final int FLAG_SUPPORTS_EJECT   = 1 << 5;
```

### 27.7.9 Virtual Documents

A "virtual document" (flagged with `FLAG_VIRTUAL_DOCUMENT`) is one that does
not have a native file representation but can be converted on demand.  For
example, a Google Docs document stored in the cloud might be virtual.  It
can be opened as a PDF or DOCX through `openTypedDocument()`, but there is no
raw file to download.

### 27.7.10 The DocumentsContract Helper

`DocumentsContract` provides static helper methods for working with documents
URIs.  These are the primary API that apps and the system picker use:

```java
// Key methods in DocumentsContract
public static Uri buildDocumentUri(String authority, String documentId) { ... }
public static Uri buildTreeDocumentUri(String authority, String treeDocumentId) { ... }
public static Uri buildChildDocumentsUri(String authority, String parentDocumentId) { ... }
public static String getDocumentId(Uri documentUri) { ... }
public static String getTreeDocumentId(Uri treeUri) { ... }
public static boolean isTreeUri(Uri uri) { ... }
```

### 27.7.11 Recent Documents

Providers that support `Root.FLAG_SUPPORTS_RECENTS` must implement
`queryRecentDocuments()`, which returns recently modified or accessed
documents.  The system's "Recents" view in DocumentsUI aggregates recent
documents from all providers.

### 27.7.12 The DocumentsUI System App

The `DocumentsUI` system app (in `packages/apps/DocumentsUI`) is the standard
file picker that users interact with.  It:

1. Queries all registered `DocumentsProvider` implementations for their roots
2. Presents a unified navigation UI across all roots
3. Handles search delegation to providers
4. Grants URI permissions to the requesting app

In Android 17 QPR2, `DocumentsUI` adds `HomeScreenFileOperationProvider` (for
`Launcher3` home-screen file copies and moves) and async query sequence-number
tracking (`documentsprovider_async_sequence_number`). Both features ship
**disabled by default** via read-only `flags.aconfig` flags. QPR2 also
introduces the `packages/modules/Files` Mainline module (`com.android.files`
APEX). It ships **disabled by default** behind `RELEASE_FILES_MODULE=false`,
and preempts `DocumentsUI` picker intents when enabled (see Section 27.14.5).

```mermaid
graph TD
    subgraph "App starts ACTION_OPEN_DOCUMENT"
        A["App calls<br/>startActivityForResult()"]
    end

    subgraph "DocumentsUI"
        B["Shows all Provider roots"]
        C["User navigates & selects"]
        D["Grants URI permission"]
    end

    subgraph "App receives result"
        E["onActivityResult()<br/>receives content:// URI"]
        F["App calls openInputStream(uri)"]
    end

    A --> B
    B --> C
    C --> D
    D --> E
    E --> F

    style B fill:#4da6e8,stroke:#333,color:#000
    style D fill:#4de84d,stroke:#333,color:#000
```

---

## 27.8 ContentObserver and Change Notifications

### 27.8.1 The Observer Pattern

Android's content provider framework includes a built-in observer pattern that
allows components to receive notifications when data changes.  This is
implemented through three cooperating classes:

```
frameworks/base/core/java/android/database/ContentObserver.java
frameworks/base/core/java/android/content/ContentResolver.java  (registerContentObserver / notifyChange)
```

### 27.8.2 ContentObserver

`ContentObserver` is an abstract class that receives change callbacks:

```java
// frameworks/base/core/java/android/database/ContentObserver.java (line 42)
public abstract class ContentObserver {
    public ContentObserver(Handler handler) {
        mHandler = handler;
        mExecutor = null;
    }

    // Override progression (oldest to newest):
    public void onChange(boolean selfChange) { }

    public void onChange(boolean selfChange, @Nullable Uri uri) {
        onChange(selfChange);
    }

    public void onChange(boolean selfChange, @Nullable Uri uri, @NotifyFlags int flags) {
        onChange(selfChange, uri);
    }

    public void onChange(boolean selfChange, @NonNull Collection<Uri> uris,
            @NotifyFlags int flags) {
        for (Uri uri : uris) {
            onChange(selfChange, uri, flags);
        }
    }
}
```

The multiple `onChange()` overloads form a delegation chain.  Newer overloads
provide more information (URIs, flags, user handle) and delegate to older ones
for backward compatibility.

### 27.8.3 Registration

Observers register through `ContentResolver`:

```java
// ContentResolver.java (line 2780)
public final void registerContentObserver(@NonNull Uri uri,
        boolean notifyForDescendants, @NonNull ContentObserver observer) {
    // ...
}
```

The `notifyForDescendants` parameter controls whether the observer is notified
for changes to URIs that are descendants of the registered URI.  For example,
registering for `content://media/external` with `notifyForDescendants=true`
will fire when `content://media/external/images/media/42` changes.

### 27.8.4 Notification

Providers (or any code with access to `ContentResolver`) fire notifications:

```java
// ContentResolver.java (line 2885)
public void notifyChange(@NonNull Uri uri, @Nullable ContentObserver observer) {
    notifyChange(uri, observer, true /* sync to network */);
}

public void notifyChange(@NonNull Uri uri, @Nullable ContentObserver observer,
        @NotifyFlags int flags) {
    // ...
}

public void notifyChange(@NonNull Collection<Uri> uris,
        @Nullable ContentObserver observer, @NotifyFlags int flags) {
    // ...
}
```

Notification flags:

```java
// ContentResolver.java (lines 719-771)
public static final int NOTIFY_SYNC_TO_NETWORK = 1 << 0;  // Trigger sync
public static final int NOTIFY_SKIP_NOTIFY_FOR_DESCENDANTS = 1 << 1;
public static final int NOTIFY_INSERT = 1 << 2;
public static final int NOTIFY_UPDATE = 1 << 3;
public static final int NOTIFY_DELETE = 1 << 4;
public static final int NOTIFY_NO_DELAY = 1 << 15;
```

### 27.8.5 The Notification Flow

```mermaid
sequenceDiagram
    participant CP as ContentProvider
    participant CR as ContentResolver
    participant CS as ContentService (system_server)
    participant CO as ContentObserver

    CP->>CR: notifyChange(uri, null, flags)
    CR->>CS: notifyChange(uri, observer, flags, userId)
    CS->>CS: Find registered observers<br/>matching this URI
    CS->>CO: onChange(selfChange, uri, flags)

    Note over CS: Delivery happens via<br/>the observer's Handler/Executor
```

The `ContentService` (running in `system_server`) maintains a tree structure
of registered observers per URI.  When `notifyChange()` is called, it walks
the tree to find all matching observers, accounting for the
`notifyForDescendants` flag.

### 27.8.6 Batch Notifications

Since Android 11, providers can batch multiple URI changes into a single
notification:

```java
getContext().getContentResolver().notifyChange(
    List.of(uri1, uri2, uri3),
    null,  // observer
    ContentResolver.NOTIFY_INSERT
);
```

This reduces the overhead of observers being called multiple times during
a batch operation.

### 27.8.7 The Transport Layer

`ContentObserver` has an inner `Transport` class that implements
`IContentObserver` -- the Binder interface used by `ContentService` to deliver
notifications across process boundaries:

```java
// ContentObserver.java
public IContentObserver getContentObserver() {
    synchronized (mLock) {
        if (mTransport == null) {
            mTransport = new Transport(this);
        }
        return mTransport;
    }
}
```

The transport ensures that `onChange()` is dispatched on the correct thread
(the `Handler` or `Executor` specified at construction time).

### 27.8.8 Common Usage Patterns

**Pattern 1: Observing Contacts Changes**

```java
ContentObserver observer = new ContentObserver(new Handler(Looper.getMainLooper())) {
    @Override
    public void onChange(boolean selfChange, @Nullable Uri uri) {
        // Refresh contacts list
    }
};
getContentResolver().registerContentObserver(
    ContactsContract.Contacts.CONTENT_URI,
    true,  // notify for descendants
    observer
);
```

**Pattern 2: CursorLoader Auto-Refresh**

`CursorLoader` automatically registers a `ContentObserver` on the URI it
queries.  When the provider calls `notifyChange()`, the loader re-queries and
delivers a fresh cursor to `onLoadFinished()`.  This is why providers must
call `notifyChange()` after mutations -- it drives the UI refresh cycle.

**Pattern 3: Provider-Side Notification**

```java
// Inside a ContentProvider subclass:
@Override
public Uri insert(Uri uri, ContentValues values) {
    long id = db.insert(TABLE, null, values);
    Uri insertedUri = ContentUris.withAppendedId(uri, id);
    getContext().getContentResolver().notifyChange(insertedUri, null);
    return insertedUri;
}
```

### 27.8.9 Sync-to-Network Flag

The `NOTIFY_SYNC_TO_NETWORK` flag tells the sync framework that the change
should be propagated to the network (i.e., trigger an upload sync):

```java
// ContentResolver.java
public static final int NOTIFY_SYNC_TO_NETWORK = 1 << 0;
```

When a sync adapter makes local changes, it typically omits this flag to
avoid triggering another sync cycle.  When a user makes a local change, the
flag is set to ensure the change reaches the server.

### 27.8.10 ContentService Architecture

`ContentService` runs in `system_server` and manages the global registry of
content observers:

```
frameworks/base/services/core/java/com/android/server/content/ContentService.java
```

Its responsibilities include:

1. **Observer registration** -- Maintaining the URI-to-observer mapping tree
2. **Change notification dispatch** -- Walking the observer tree on
   `notifyChange()` and calling `onChange()` on each matching observer
3. **Sync scheduling** -- Triggering sync adapter runs when
   `NOTIFY_SYNC_TO_NETWORK` is set
4. **Cross-user notification** -- Ensuring that observers registered for
   specific users only receive notifications for that user

The observer tree is organized hierarchically by URI segments, allowing
efficient prefix matching for the `notifyForDescendants` feature.

### 27.8.11 Notification Coalescing

Providers often perform multiple mutations in a single batch (e.g., inserting
100 contacts during sync).  Without coalescing, this would fire 100 separate
observer notifications, causing the UI to refresh 100 times.

Two strategies address this:

1. **Batch notification** -- The provider delays calling `notifyChange()` until
   the batch is complete, then fires a single notification on the parent URI.

2. **Collection-based notification** -- Using the `notifyChange(Collection<Uri>,
   ...)` overload to deliver all changed URIs in a single callback.

CalendarProvider uses a debounce strategy with a broadcast timeout:

```java
// CalendarProvider2.java (line 385)
private static final long UPDATE_BROADCAST_TIMEOUT_MILLIS =
    DateUtils.SECOND_IN_MILLIS;
```

Any change notifications within a 1-second window are collapsed into a single
broadcast.  A separate `SYNC_UPDATE_BROADCAST_TIMEOUT_MILLIS` (30 seconds)
coalesces the noisier stream of changes that sync adapters produce.

### 27.8.12 Cursor Auto-Refresh via setNotificationUri

When a provider returns a `Cursor` from `query()`, it should call
`setNotificationUri()` on the cursor:

```java
Cursor c = db.query(...);
c.setNotificationUri(getContext().getContentResolver(), uri);
return c;
```

This causes the cursor to register a `ContentObserver` on the specified URI.
When `notifyChange()` is called for that URI, the cursor's `onChange()` fires,
which in turn signals any `CursorLoader` watching it to re-query.

This mechanism is what makes the "load data, observe changes, auto-refresh"
pattern work without any explicit polling:

```mermaid
graph TD
    A["CursorLoader.loadInBackground()"] --> B["ContentResolver.query()"]
    B --> C["Cursor with<br/>notification URI"]
    C --> D["ContentObserver<br/>registered on URI"]

    E["Some mutation happens"] --> F["provider.notifyChange(uri)"]
    F --> G["ContentService dispatches<br/>to Cursor's observer"]
    G --> H["Cursor.onChange()"]
    H --> I["CursorLoader detects change"]
    I --> J["CursorLoader.forceLoad()"]
    J --> A

    style C fill:#4da6e8,stroke:#333,color:#000
    style F fill:#4de84d,stroke:#333,color:#000
```

---

## 27.9 Cross-Process Data Sharing

### 27.9.1 Permission Model

Content providers use a layered permission model:

```mermaid
graph TD
    A["Incoming Request"] --> B{Provider exported?}
    B -- No --> F{"Check URI<br/>permissions"}
    B -- Yes --> D{"Check read/write<br/>permission"}
    D -- Denied --> E{"Check path<br/>permissions"}
    E -- Denied --> F
    F -- Denied --> G["Return empty cursor<br/>or throw SecurityException"]
    D -- Granted --> H["Allow"]
    E -- Granted --> H
    F -- Granted --> H

    style A fill:#4da6e8,stroke:#333,color:#000
    style H fill:#4de84d,stroke:#333,color:#000
    style G fill:#e87d4d,stroke:#333,color:#000
```

### 27.9.2 Provider-Level Permissions

The simplest permission model uses the provider's declared read and write
permissions:

```xml
<provider
    android:readPermission="com.example.READ"
    android:writePermission="com.example.WRITE"
    ... />
```

Any caller with the appropriate permission gets full access to the provider.

### 27.9.3 Path Permissions

`PathPermission` allows finer-grained control over specific URI paths:

```xml
<provider ...>
    <path-permission
        android:pathPrefix="/private/"
        android:readPermission="com.example.READ_PRIVATE"
        android:writePermission="com.example.WRITE_PRIVATE" />
</provider>
```

Path permissions are checked in `ContentProvider.Transport` after the
provider-level check fails:

```java
// ContentProvider.java -- inside Transport
private int enforceReadPermission(...) {
    // 1. Check provider-level readPermission
    // 2. Check each PathPermission that matches the URI
    // 3. Check URI permission grants
}
```

### 27.9.4 URI Permission Grants

URI grants are the most flexible permission mechanism.  They allow temporary
access to specific URIs without requiring the caller to hold any permanent
permission.

**Granting via Intent:**

```java
Intent intent = new Intent(Intent.ACTION_VIEW);
intent.setData(contentUri);
intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
startActivity(intent);
```

**Granting programmatically:**

```java
grantUriPermission("com.example.other",
    contentUri,
    Intent.FLAG_GRANT_READ_URI_PERMISSION);
```

**Provider must declare support:**

```xml
<provider
    android:grantUriPermissions="true"
    ... />
```

Or for specific paths:

```xml
<provider ...>
    <grant-uri-permission android:pathPrefix="/shared/" />
</provider>
```

### 27.9.5 URI Grant Management

The `UriGrantsManager` system service tracks active URI permission grants:

```java
// frameworks/base/core/java/android/app/UriGrantsManager.java
```

Grants are stored persistently by the `UriGrantsManagerService` and can survive
across reboots (for grants with `FLAG_GRANT_PERSISTABLE_URI_PERMISSION`).

```mermaid
sequenceDiagram
    participant App1 as App A (sender)
    participant AMS as ActivityManagerService
    participant UGM as UriGrantsManager
    participant App2 as App B (receiver)
    participant CP as ContentProvider

    App1->>AMS: startActivity(intent + FLAG_GRANT_READ_URI_PERMISSION)
    AMS->>UGM: grantUriPermission(appB, uri, READ)
    UGM->>UGM: Record grant: {uid, uri, mode, time}
    AMS->>App2: Launch activity with data=uri

    App2->>CP: query(uri)
    CP->>CP: Transport.enforceReadPermission()
    CP->>UGM: checkUriPermission(uri, callingUid, READ)
    UGM-->>CP: GRANTED
    CP-->>App2: Cursor
```

### 27.9.6 Persistable URI Permissions

For long-lived access (e.g., a user picks a file via SAF), apps can take
persistable permissions:

```java
getContentResolver().takePersistableUriPermission(uri,
    Intent.FLAG_GRANT_READ_URI_PERMISSION);
```

These survive reboots and are tracked by the system.  The app can query its
persisted permissions:

```java
List<UriPermission> perms = getContentResolver().getPersistedUriPermissions();
```

### 27.9.7 Cross-User Access

Content providers support cross-user URI access for system components.
A URI can embed a user ID:

```
content://10@com.android.contacts/contacts
```

The `ContentProvider.Transport` strips this user ID prefix and validates that
the caller has `INTERACT_ACROSS_USERS` or `INTERACT_ACROSS_USERS_FULL`
permission.

For clone profiles, certain authorities are redirected.  MediaProvider is
explicitly handled:

```java
// ContentProvider.java (line 162)
public static boolean isAuthorityRedirectedForCloneProfile(String authority) {
    return MediaStore.AUTHORITY.equals(authority);
}
```

### 27.9.8 The AttributionSource Chain

Modern content provider IPC carries an `AttributionSource` that describes
not just the immediate caller, but the entire chain of callers:

```java
// IContentProvider interface
Cursor query(@NonNull AttributionSource attributionSource, Uri url, ...)
```

This is critical for scenarios where App A delegates access to App B, which
then calls the provider.  The provider can see both apps in the attribution
chain and verify that the original caller is authorized.

### 27.9.9 AppOps Integration

Beyond static permissions, content providers integrate with `AppOpsManager`
for runtime permission enforcement.  The `Transport` class checks AppOps
before delegating to the provider:

```java
// ContentProvider.java (Transport inner class)
volatile AppOpsManager mAppOpsManager = null;
volatile int mReadOp = AppOpsManager.OP_NONE;
volatile int mWriteOp = AppOpsManager.OP_NONE;
```

This allows the system to revoke access at runtime (e.g., when a user
disables a permission via Settings) without requiring a process restart.

### 27.9.10 Permission Enforcement Flow in Detail

The complete permission enforcement flow within `ContentProvider.Transport`
follows this decision tree:

```mermaid
flowchart TD
    A["Incoming Request"] --> C{"Same UID<br/>as provider?"}
    C -- Yes --> Z["Allowed"]
    C -- No --> D{"Provider exported<br/>and user allowed?"}
    D -- Yes --> F{"Check provider-level<br/>permission"}
    D -- No --> H{"Check URI<br/>permission grants"}
    F -- Granted --> I{"Check AppOps<br/>(read/write op)"}
    F -- Not Granted --> G{"Check path-level<br/>permissions"}
    G -- Granted --> I
    G -- Not Granted --> H
    H -- Granted --> I
    H -- Not Granted --> J["For query: return empty cursor<br/>For others: SecurityException"]
    I -- Allowed --> Z
    I -- Denied --> J

    style Z fill:#4de84d,stroke:#333,color:#000
    style J fill:#e87d4d,stroke:#333,color:#000
```

Note two subtleties of this flow.  A non-exported provider is not an
immediate denial.  The component and path permission checks are skipped, but
the URI-permission-grant check still runs.  This is exactly how non-exported
`FileProvider`s hand out access via `grantUriPermission()`.

And AppOps is an extra gate applied *after* a successful permission or grant check.
`enforceReadPermission()` only consults the AppOp once
`enforceReadPermissionInner()` returns granted.  AppOps can turn an allow
into a denial, never the reverse.

(The testing flag set by
`attachInfo(..., testing=true)` is not a permission bypass -- it only
suppresses AppOps registration in `setAppOps()`.)

For `query()` operations, a hard permission denial still throws a
`SecurityException`.  A *soft* denial is different.  It is an AppOps "ignored"
outcome, as when a runtime permission has been revoked.  It returns an
empty cursor with the correct column names instead.  This preserves API compatibility
and prevents apps from crashing when permissions are revoked at runtime.

For `insert()`, `update()`, and `delete()`, permission denial throws a
`SecurityException`.

### 27.9.11 URI Grant Persistence

URI permission grants can be either temporary or persistent:

**Temporary grants** last until the receiving component (Activity) is finished,
or until the system revokes them due to memory pressure.  They are created by:

```java
intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION
              | Intent.FLAG_GRANT_WRITE_URI_PERMISSION);
```

**Persistent grants** survive reboots and must be explicitly taken by the
receiver:

```java
intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION
              | Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION);
// ...
// In the receiving Activity:
getContentResolver().takePersistableUriPermission(uri,
    Intent.FLAG_GRANT_READ_URI_PERMISSION);
```

The system limits the number of persisted URI permissions per app (typically
512) to prevent unbounded growth.

### 27.9.12 The grantUriPermission Stack

When `grantUriPermission()` is called, the following validation occurs:

1. The calling UID must itself hold read/write access to the URI. It gets
   this access from the provider's declared permissions and path
   permissions, or from an existing URI grant strong enough to re-grant
2. The provider must have `grantUriPermissions="true"` or a matching
   `<grant-uri-permission>` element
3. The target package must exist
4. The grant is recorded in `UriGrantsManagerService`

```mermaid
sequenceDiagram
    participant App as Source App
    participant AMS as ActivityManagerService
    participant UGM as UriGrantsManagerService
    participant PMS as PackageManagerService

    App->>AMS: grantUriPermission(targetPkg, uri, flags)
    AMS->>UGM: grantUriPermission(...)
    UGM->>PMS: getProviderInfo(authority)
    PMS-->>UGM: ProviderInfo
    UGM->>UGM: checkGrantUriPermission() against ProviderInfo
    UGM->>UGM: Allows grants? Patterns match? Caller holds access?
    UGM->>UGM: Record: {sourceUid, targetUid, uri, flags}
    UGM->>UGM: If persistent: write to XML
```

### 27.9.13 ContentProviderOperation Security

Batch operations via `applyBatch()` inherit the same permission model as
individual calls.  The entire batch arrives in a single IPC call.  Even so,
`Transport.applyBatch()` walks the operation list up front and enforces read
or write permission for each operation's URI before it delegates to the
provider.  A denial aborts the batch with an `OperationApplicationException`.
The results are cached per URI (in `ArraySet`s of already-checked read and
write URIs), so a URI that repeats across operations is only checked once.

This means that an app with permission to write to the provider can
perform any mix of inserts, updates, and deletes in a single batch.

### 27.9.14 The DEPRECATE_DATA_COLUMNS Mechanism

The `DEPRECATE_DATA_COLUMNS` mechanism in `ContentResolver` transforms file
paths into content URIs transparently:

```java
// ContentResolver.java (line 137 and line 149)
public static final boolean DEPRECATE_DATA_COLUMNS = true;
public static final String DEPRECATE_DATA_PREFIX = "/mnt/content/";
```

Suppose an app reads the `_data` column from MediaStore and gets a path like
`/mnt/content/0@media/external/images/media/42`.  The interception happens
inside the app's own process, not in FUSE.  `AndroidForwardingOs` is the
libcore `Os` forwarding shim installed in every app process, at
`frameworks/base/core/java/android/app/AndroidForwardingOs.java`.  It checks
calls like `open()`, `access()`, `stat()`, and `unlink()` for the
`/mnt/content/` prefix.  It converts the path back into a `content://` URI.
Then it routes the operation through `ContentResolver`, which performs proper
permission checking.

This migration path allows legacy apps that relied on file paths to continue
working while still enforcing scoped storage permissions.

---

## 27.10 Android 17 Changes for Content Providers

Android 17 (SDK 37, codename Cinnamon Bun) introduced no sweeping redesign of
the content-provider model.  The `IContentProvider` shape, the `Transport`
permission flow, and the `CursorWindow` transport are all unchanged.  The
changes are targeted: a hardening of file-open modes, a more precise ANR
contract for `ContentProviderClient`, and the formalization of device-aware
settings.  This section collects them.

### 27.10.1 File-Open Mode Sanitization

As described in Section 27.1.11, `ContentProvider.Transport` now passes every
`openFile()` / `openAssetFile()` mode string through `validateFileMode()`
before permission checking and delegation.  The motivation is a security fix.
A caller could request a read open (`r`) but accidentally (or maliciously)
set the truncate (`t`) or append (`a`) bit.  Previously this could cause writes
through what looked like a read path.  The transport now silently strips `t`
and `a` whenever the write bit `w` is absent.

```mermaid
flowchart TD
    A["Caller: openFile(uri, mode)"] --> B["Transport.validateFileMode(mode)"]
    B --> C{"mode contains w?"}
    C -- "Yes" --> D["mode unchanged"]
    C -- "No" --> E["strip t and a bits"]
    D --> F["enforceFilePermission(updatedMode)"]
    E --> F
    F --> G["provider.openFile(uri, updatedMode)"]

    style A fill:#4da6e8,stroke:#333,color:#000
    style E fill:#e87d4d,stroke:#333,color:#000
    style G fill:#4de84d,stroke:#333,color:#000
```

The fix is intentionally lenient (drop bits, do not throw).  This avoids
breaking apps that pass sloppy mode strings.  The net effect is that a
read-only grant can no longer be coerced to truncate a file.

### 27.10.2 ContentProviderClient ANR on Cancellation

For a long time, `ContentProviderClient.setDetectNotResponding(long)` has let a
caller arm a watchdog.  If a remote provider call blocks longer than the
configured timeout, the provider process is killed with an ANR.  The original
timeout was fixed.  It started when the call was made.  This is awkward for
long-running cancellable calls: a `query()` or `call()` that legitimately runs
for a while but honors a `CancellationSignal`.

Android 17 adds the system API `setDetectNotRespondingOnCancel(long, long)`,
gated by the flag
`android.content.flags.enable_content_provider_client_anr_on_cancel`:

```java
// frameworks/base/core/java/android/content/ContentProviderClient.java (line 223)
@SystemApi
@FlaggedApi(FLAG_ENABLE_CONTENT_PROVIDER_CLIENT_ANR_ON_CANCEL)
@RequiresPermission(android.Manifest.permission.REMOVE_TASKS)
public void setDetectNotRespondingOnCancel(
        @DurationMillisLong long timeoutFixedMillis,
        @DurationMillisLong long timeoutOnCancelMillis) {
    // ...
}
```

It configures two independent timeouts:

| Parameter | Applies to | Clock starts |
|-----------|-----------|--------------|
| `timeoutFixedMillis` | Calls without a `CancellationSignal`, plus cancellable calls when `timeoutOnCancelMillis` is 0 | When the call is made |
| `timeoutOnCancelMillis` | Only calls that take a `CancellationSignal` | When the cancellation signal is fired |

For a cancellable call, the watchdog therefore measures how long the provider
takes to honor a cancel.  It does not measure how long the call has been
running. The legacy `setDetectNotResponding(long)` is now a thin wrapper that
delegates with a zero on-cancel timeout.  Existing callers therefore behave
exactly as before.

Internally, the client schedules its watchdog runnables (`NotRespondingRunnable`,
`CallNotCancelledRunnable`) in `beforeRemote()` and clears them in
`afterRemote()`.  Android 17 also added an `afterRemote()` overload that takes
the `CancellationSignal`.  With it, the client can detach its on-cancel listener
once a call returns.  This stops a cancel fired *after* the call completed from
tripping the ANR detector.  That cancel was a former source of false-positive
ANRs.

### 27.10.3 ContentProviderClient Refactor

Independent of the ANR work, `ContentProviderClient`'s per-operation
boilerplate was consolidated in Android 17.  Each remote call had the same
repetitive pattern: arm the watchdog, make the Binder call, translate
`RemoteException` / `DeadObjectException`, and disarm the watchdog.  This
pattern was factored into a small set of helper executors and functional
interfaces.  This is an internal cleanup with no API surface change.  It is why
the per-method bodies in this file are now much shorter than in earlier
releases.  Each public method funnels its remote call through a shared executor that owns the ANR and
exception handling.

### 27.10.4 Device-Aware Settings

The per-virtual-device settings story described in Section 27.6.8 was promoted
to a first-class, documented behavior in the Android 17 timeframe.  Both the
`call()` fast path and the legacy mutation path capture the calling device ID
via `getDeviceId()`.  They thread it through the setting key (Section 27.6.10).
So `Secure` and `System` settings can carry a virtual-device override.  The
override falls back to the default-device value when absent.

As noted earlier,
these overrides are deliberately ephemeral (never persisted) because virtual
devices themselves are ephemeral.  The mechanism is restricted to the `Secure`
and `System` namespaces.  `Global`, `config`, and `ssaid` remain
device-agnostic.

---

## 27.11 CallLogProvider: A Concrete Provider Example

The system call-log database lives behind the `CallLogProvider` content
provider (authority `call_log`), exposed through the
`android.provider.CallLog` URIs. Despite the name, the provider itself is not
in `packages/providers/CallLogProvider/` -- it is implemented at
`packages/providers/ContactsProvider/src/com/android/providers/contacts/CallLogProvider.java`
and declared in the ContactsProvider manifest. The
`packages/providers/CallLogProvider/` package ships only the backup half: the
`CallLogBackupAgent` and `CallLogChangeReceiver` that back the log up. It is
a useful concrete example because it pairs a real-world `ContentProvider`
(the call-log store) with a `BackupAgent` in a companion package. The backup
half is implemented by
`packages/providers/CallLogProvider/src/com/android/calllogbackup/CallLogBackupAgent.java`,
which extends `android.app.backup.BackupAgent` and reads and writes call rows
through the provider during backup and restore.

Three details are worth calling out:

- **Deduplication on restore.** `CallLogBackupAgent` does not blindly re-insert
  every backed-up row. `removeDuplicateCalls()` matches incoming rows against
  the existing log (keyed on date and number). This way a restore onto a device
  that already has overlapping history does not produce duplicates. In Android
  17 QPR2, `CallLogProvider` removed the `batch_deduplication_enabled` flag
  (along with `calllogbackup_flags.aconfig`), so `restoreCallBatch()` runs
  `removeDuplicateCalls()` unconditionally (`CallLogBackupAgent.java:383-391`).
- **Phone-account handling.** Call rows carry the originating
  `PhoneAccountHandle` (`PHONE_ACCOUNT_COMPONENT_NAME`, `PHONE_ACCOUNT_ID`,
  `PHONE_ACCOUNT_ADDRESS`). On backup the agent can mark a telephony account's
  ID as migration-pending (`IS_PHONE_ACCOUNT_MIGRATION_PENDING`).  Then a restore
  onto a device with a different SIM can re-map the account by ICCID rather than
  by a stale component name.
- **Change-driven backup.** `CallLogChangeReceiver` listens for the internal
  `CALL_LOG_CHANGE` broadcast and calls `BackupManager.dataChanged()`.  Edits
  to the log therefore schedule a fresh backup pass.  Periodic backups are
  not the only trigger.

This chapter covers the provider mechanics.  For *who* writes call-log entries in
the first place (the in-call service and the telephony stack), see Chapter 36,
Telephony and RIL.

## 27.12 ContactsKeysProvider: End-to-End-Encryption Contact Keys

A newer provider, `packages/providers/ContactsKeysProvider/`, backs the
`android.provider.E2eeContactKeysManager` API and stores per-contact
end-to-end-encryption keys.  Messaging apps use these keys to verify the
identity of the contacts they talk to. The provider class is
`packages/providers/ContactsKeysProvider/src/com/android/providers/contactkeys/E2eeContactKeysProvider.java`.
It declares the authority `com.android.contactkeys.contactkeysprovider` and is
annotated `@FlaggedApi`.  It is therefore part of a flag-gated API surface
(`E2eeContactKeysManager` lives at
`frameworks/base/core/java/android/provider/E2eeContactKeysManager.java`).

It is a good counterpoint to the CRUD-style providers earlier in this chapter
because it deliberately does *not* use the table model. The `query()`,
`insert()`, `update()`, `delete()`, and `getType()` overrides are no-ops.
Everything goes through `call()`.  It dispatches by method name to operations
like update-or-insert a contact key, fetch a contact's keys, and manage the
device's own self-keys. Access is gated by the standard `READ_CONTACTS` and
`WRITE_CONTACTS` permissions declared on the `<provider>` in its manifest, plus
finer-grained checks in
`packages/providers/ContactsKeysProvider/src/com/android/providers/contactkeys/util/E2eeContactKeysPermissions.java`.
For the threat model behind end-to-end-encryption key verification, see
Chapter 40, Security.

## 27.13 PartnerBookmarksProvider: Read-Only OEM Bookmarks

`packages/providers/PartnerBookmarksProvider/` is a small bundled provider that
exposes a set of default browser bookmarks an OEM or carrier ships with the
device. The provider class
(`packages/providers/PartnerBookmarksProvider/src/com/android/providers/partnerbookmarks/PartnerBookmarksProvider.java`)
lives in the package `com.android.providers.partnerbookmarks` and registers the
authority `com.android.partnerbookmarks`. A browser reads the partner bookmarks
once, on first run, through the contract in
`packages/providers/PartnerBookmarksProvider/src/com/android/providers/partnerbookmarks/PartnerBookmarksContract.java`
and imports them into its own bookmark store.

It is useful here for two reasons. First, it is read-only: `query()` is
implemented, but `insert()`, `update()`, and `delete()` all throw
`UnsupportedOperationException`. A provider does not have to back every CRUD
verb, and one that only exposes data declares that by refusing the mutating
calls.

Second, it shows how a provider can seed a real SQLite database from
its own resources. The provider builds its database from the string-array
`bookmarks` (alternating title and URL entries) and the `bookmark_preloads`
icon array in `res/values/`.  It rebuilds the database whenever the MCC/MNC or
locale configuration changes.  It serves queries with a `SQLiteQueryBuilder`
over that database.  Only the partner-folder-ID URI is answered directly with
a `MatrixCursor`. An OEM customizes the shipped bookmarks by overlaying those
resources rather than by writing to the provider.

The contract exposes one table, `bookmarks`, addressed at
`content://com.android.partnerbookmarks/bookmarks`, whose rows are either a
bookmark (`BOOKMARK_TYPE_BOOKMARK`) or a folder (`BOOKMARK_TYPE_FOLDER`). The
import expects a single top-level folder whose `PARENT` is
`BOOKMARK_PARENT_ROOT_ID`.  More than one root-level entry causes the import to
fail.  This keeps a partner's bookmark tree well-formed. Favicons and
touch-icons ride along as `FAVICON` and `TOUCHICON` blob columns so the browser
can show them without a network fetch.

---

## 27.14 Android 17 QPR2 Provider Updates

Android 17 QPR2 (`android-17.0.0_r2`, SDK `37.2` / `CINNAMON_BUN_2`) adds new
providers, permission changes, and media tracking across the platform provider
packages.

### 27.14.1 ContactsProvider: PeopleProvider and Color Columns

`ContactsProvider` adds `PeopleProvider`, a read-only hub backed by
`android.provider.PeopleContract` (`frameworks/base/core/java/android/provider/PeopleContract.java`).
The feature is gated by `android.provider.enable_people_contract`
(`frameworks/base/core/java/android/provider/flags.aconfig:102`).
It lets dialers and contacts apps query person and group metadata from
third-party VoIP and messaging apps registered as People Directories.

```
packages/providers/ContactsProvider/src/com/android/providers/contacts/people/PeopleProvider.java
packages/providers/ContactsProvider/src/com/android/providers/contacts/people/PeopleProviderDelegate.java
packages/providers/ContactsProvider/src/com/android/providers/contacts/people/maintenance/PeopleMaintenanceJobService.java
```

`PeopleProvider` registers the authorities `people;com.android.people`
(`packages/providers/ContactsProvider/AndroidManifest.xml:99-104`). Apps
opt in as a People Directory by exporting a `ContentProvider` with the
`<property android:name="android.content.PeopleDirectory" android:value="true" />`
manifest tag. `PeopleDirectoryManager` discovers these directories and indexes
them in `PeopleDirectoryDbHelper`.

#### PeopleProvider Query, Backfill, and Interaction Architecture

```mermaid
flowchart LR
    Client["Client App (Dialer / Contacts)"] -->|"query(QUERY_ARG_QUERIES)"| PP["PeopleProvider /<br/>PeopleProviderDelegate"]
    PP -->|"read cached rows"| Cache["PeopleCacheDbHelper<br/>(people_cache.db)"]
    PP -.->|"enqueue missing/stale"| Sched["PeopleMaintenanceScheduler<br/>(JobScheduler)"]
    Sched --> Job["PeopleMaintenanceJobService"]
    Job -->|"query directory"| Dir["3P People Directory<br/>(PeopleDirectory property)"]
    Job -->|"backfill rows"| Cache
    PP -.->|"notifyChange(EXTRA_NOTIFICATION_URI)"| Client
    Client -->|"call(METHOD_CREATE_INTERACTION_INTENT)"| PP
    PP -->|"returns PendingIntent"| Client
    Client -->|"launch PendingIntent<br/>(ACTION_START_PEOPLE_INTERACTION)"| Dir
```

Queries must pass structured `Bundle` arguments via `QUERY_ARG_QUERIES`
(`PeopleContract.java:221-236`). Calls to `insert()`, `update()`, `delete()`,
and string-selection `query()` throw `UnsupportedOperationException`
(`PeopleProvider.java:155-233`).

The hidden helper `PeopleContractInternal`
(`frameworks/base/core/java/android/provider/PeopleContractInternal.java:39-312`,
also gated by `enable_people_contract`) validates directory URIs and parses sub-queries at
the IPC boundary. It defines the `UriType` enum (`PERSON`, `GROUP`, and `DIRECTORIES`) and
enforces allowed selection types per URI. It also converts `QUERY_ARG_QUERIES` bundles to
and from typed `SubQuery` records (`PeopleContract.java:438-442`), which `ContactsProvider`'s
`people/core/` helpers reuse.

When cached rows in `people_cache.db`
(`PeopleCacheDbHelper.java:35`) are missing or expired,
`PeopleMaintenanceScheduler` schedules `PeopleMaintenanceJobService` via
`JobScheduler` to backfill from directory providers (`PeopleMaintenanceJobService.java:38-102`).
Clients observe `EXTRA_NOTIFICATION_URI` or `CONTENT_NOTIFICATION_URI` to
re-query after backfill completes. To launch a call or message, clients invoke
`call()` with `METHOD_CREATE_INTERACTION_INTENT`, which returns a
provider-minted `PendingIntent` targeting the directory app's
`ACTION_START_PEOPLE_INTERACTION` activity (`PeopleProviderDelegate.java:347-479`).

Permission enforcement differs across the two providers in
`ContactsProvider/AndroidManifest.xml`. `PeopleProvider` omits manifest
`readPermission` and `writePermission` attributes (`AndroidManifest.xml:99-104`).
Instead, `PeopleProviderDelegate.enforceManageContactsPermissions()` checks
`MANAGE_CONTACTS` (when `android.permission.flags.manage_contacts_permission_enabled`
is active) or `READ_CONTACTS` on `query()` and `call()`
(`PeopleProviderDelegate.java:503-511`).

Meanwhile, `ContactsProvider2` declares two `<provider>` entries gated by
`android.security.fix_wm_deadlock_in_content_uri_permission_apis`
(`AndroidManifest.xml:56-97`). When the flag is enabled, the manifest drops
static `readPermission` and `writePermission` and sets
`android:forceUriPermissions="true"`. `ContactsProvider2.onCreate()` then calls
`setReadPermission()` and `setWritePermission()` programmatically
(`ContactsProvider2.java:1847-1850`). Its `enforceReadPermissionInner()`,
`enforceWritePermissionInner()`, and `checkUriPermission()` overrides fall back
to `MANAGE_CONTACTS` when `manage_contacts_permission_enabled` is also active
(`ContactsProvider2.java:1734-1827`).

Separately, `ContactsContract` adds hidden `COLOR` and `COLOR_FLAGS` columns
for contacts and raw contacts (`ContactsContract.java:994-1002`).
`ContactsDatabaseHelper` adds those columns in schema versions 1801 and 1802
(`ContactsDatabaseHelper.java:159, 3609-3647`), and
`AbstractContactAggregator` propagates them during aggregation
(`AbstractContactAggregator.java:364-377, 1491-1497`).

### 27.14.2 ContactsPicker: MANAGE_CONTACTS Migration and Forwarding Hardening

In Android 17 QPR2, `ContactsPicker` (`minSdkVersion` and `targetSdkVersion`
37) switches from `READ_CONTACTS` to `MANAGE_CONTACTS`
(`packages/apps/ContactsPicker/AndroidManifest.xml:46-49`). The manifest keeps
`READ_CONTACTS` only when
`!android.security.fix_wm_deadlock_in_content_uri_permission_apis`. This aligns
with `ContactsProvider2`'s `MANAGE_CONTACTS` fallback and avoids deadlock-prone
URI permission checks.

The picker also tightens activity forwarding and overlay defense:

- **Tapjacking defense:** `ContactsPickerActivity.onCreate()` calls
  `window.setHideOverlayWindows(true)` using `HIDE_OVERLAY_WINDOWS`
  (`ContactsPickerActivity.kt:65`, `AndroidManifest.xml:53`).
- **Pre-37 `ACTION_PICK_CONTACTS` support:** `ContactsViewModel.shouldHandleIntent()`
  accepts `ACTION_PICK_CONTACTS` even when the caller targets an SDK below 37
  (`ContactsViewModel.kt:289-298`).
- **Caller-attributed `ACTION_PICK` forwarding:** Legacy `ACTION_PICK` intents
  from older callers are forwarded via `startActivityAsCaller()` with
  `START_ACTIVITY_AS_CALLER` (`ContactsPickerActivity.kt:196, 290`,
  `AndroidManifest.xml:54`).

### 27.14.3 DownloadProvider: Local Network, Loopback, and Network Security

`DownloadProvider` updates its manifest permissions and TLS/cleartext handling
in Android 17 QPR2 (`packages/providers/DownloadProvider/AndroidManifest.xml`):

- **Local network and loopback permissions:** The manifest adds
  `ACCESS_LOCAL_NETWORK` and `USE_LOOPBACK_INTERFACE` (`AndroidManifest.xml:66-68`).
  In the framework manifest, `USE_LOOPBACK_INTERFACE` uses
  `android:featureFlag="android.permission.flags.use_loopback_interface_permission_enabled"`
  (`frameworks/base/core/res/AndroidManifest.xml:3944-3949`, `flags.aconfig:744`,
  enabled in `cp2a` and `trunk_staging`). Its public `@FlaggedApi` constant uses
  `android.permission.flags.full_loopback_protections_enabled`
  (`frameworks/base/core/api/current.txt:384`, `flags.aconfig:279`, enabled only
  in `trunk_staging`). `DownloadProvider` holds `USE_LOOPBACK_INTERFACE` for CTS
  local HTTP server tests (marked with a `TODO` until tests receive the loopback
  AppOp).
- **Network security config:** `DownloadProvider` adds
  `packages/providers/DownloadProvider/res/xml/network_security_config.xml:17-19`
  with `<base-config cleartextTrafficPermitted="true" />` and keeps
  `android:usesCleartextTraffic="true"` (`AndroidManifest.xml:76-77`).
- **Per-package policy isolation:** `RealSystemFacade.getSSLContextForPackage()`
  applies the calling app's `NetworkSecurityPolicy` via
  `X509TrustManagerExtensions.setNetworkSecurityPolicy()` and
  `ConscryptNetworkSecurityPolicy` when
  `android.security.dynamic_network_security_policy` is enabled
  (`RealSystemFacade.java:102-110`).
- **SAF base class migration:** `DownloadStorageProvider` now extends
  `com.android.internal.content.FileSystemProvider`
  (`DownloadStorageProvider.java:86`) after removing `@Hide` `DocumentsContract`
  helpers.

### 27.14.4 MediaProvider: Deleted Files, Gain Map Detection, and Signature

Android 17 QPR2 extends `MediaStore` and the `com.android.mediaprovider` APEX
in four areas:

- **Deleted-files tracking (`enable_deleted_files_api`):** `MediaStore.queryDeletedFiles()`
  (`MediaStore.java:3016-3021`) queries the new `deleted_files` table in
  `external.db` (`DatabaseHelper.java:2291-2299`) through
  `content://media/external/deleted_files` (`LocalUriMatcher.java:235`).
  `DeletedFilesHelper` records deletions and purges re-inserted IDs. For callers
  that are not storage managers, it filters query results by permitted
  `MEDIA_TYPE` values (`DeletedFilesHelper.java:59-178`).
  Internal volumes and unmounted volumes are excluded.
- **Gain map detection (`enable_gainmap_detection`):** `MediaStore.Images.ImageColumns.HAS_GAIN_MAP`
  (`"has_gain_map"`, `MediaStore.java:3786-3788`) records whether an image
  carries a gain map. `ModernMediaScanner` calls `GainmapUtils.hasGainmap()`
  (`ModernMediaScanner.java:1816-1824`, `GainmapUtils.java:89-112`) for JPEG
  (Ultra HDR XMP or ISO 21496-1 `APP2`), PNG (`gmAP` chunk), and HEIC/HEIF/AVIF
  (`tmap` box). `GainmapBackfill` populates existing rows asynchronously.
- **`Signature` bundled in APEX (`enable_signature`):** `packages/providers/MediaProvider/apex/Android.bp:26-30`
  packages the `Signature` app inside `com.android.mediaprovider`. Its
  `SignatureProvider` (`packages/providers/MediaProvider/signature/src/com/android/signature/provider/SignatureProvider.kt:55-165`,
  authority `com.android.signature.provider`) streams PNG signatures over
  `openFile()` when `com.android.signature.flags.enable_signature` is enabled.
- **Network security config:** `MediaProvider` declares
  `packages/providers/MediaProvider/res/xml/network_security_config.xml`
  (`AndroidManifest.xml:114`) with `<base-config cleartextTrafficPermitted="true" />`.

### 27.14.5 DocumentsUI and the Files Mainline Transition

`DocumentsUI` adds two QPR2 features while preparing for future replacement by
the new `packages/modules/Files` Mainline module:

- **`HomeScreenFileOperationProvider`:** `packages/apps/DocumentsUI/src/com/android/documentsui/provider/HomeScreenFileOperationProvider.kt:83-167`
  exposes `call()` methods (`moveToHomeScreen`, `copyToHomeScreen`,
  `moveOrCopyToHomeScreen`) under authority
  `com.android.documentsui.home_screen_file_operations`. It lets `Launcher3`
  enqueue `FileOperationService` jobs to the home screen. Access requires the
  `signature|recents` permission
  `com.android.documentsui.HOME_SCREEN_FILE_OPERATIONS`. The provider is
  **disabled by default** via
  `com.android.documentsui.flags.homescreen_file_operations_contentprovider`
  (`is_fixed_read_only: true`, `DocumentsUI/AndroidManifest.xml:58-61, 293-299`,
  `packages/apps/DocumentsUI/flags.aconfig:212-218`).
- **Async directory query sequence numbers:** In `SearchV2`,
  `BaseFileLoader.applyAsyncQueryArgs()` passes `QUERY_ARG_USE_ASYNC` and
  `QUERY_ARG_REQUERY_SEQUENCE` (`Shared.java:121, 128`) for system providers
  (`BaseFileLoader.kt:127-143`). `deliverResult()` captures returned sequence
  tokens while `DocumentsContract.EXTRA_LOADING` is true
  (`BaseFileLoader.kt:168-185`). This feature ships **disabled by default** behind
  `com.android.documentsui.flags.documentsprovider_async_sequence_number`
  (`is_fixed_read_only: true`, `packages/apps/DocumentsUI/flags.aconfig:188-194`,
  with no `ENABLED` override in `build/release/aconfig/`).
- **`packages/modules/Files` coexistence (disabled by default):** Android 17
  QPR2 introduces `packages/modules/Files` (`com.android.files` APEX and
  `FilesApp`), gated off by default via `RELEASE_FILES_MODULE=false`
  (`build/release/flag_declarations/RELEASE_FILES_MODULE.textproto:1-8`). When
  enabled, `FilesApp`'s `PickActivity` preempts `DocumentsUI` via higher
  intent-filter priorities (`130` for `ACTION_GET_CONTENT` and `110` for
  document picker actions vs. `120` and `100` in `DocumentsUI`). Note that
  `LocalDocumentsProvider` in `FilesApp` is still partially stubbed in QPR2.

### 27.14.6 `PeopleService` Entity Linkage and PWM Inference

Under `frameworks/base/services/people/`, Android adds an entity-linkage graph and
configurable inference registry alongside the legacy conversation prediction code.
`EntityLinkageManager`
(`frameworks/base/services/people/java/com/android/server/people/prediction/linkage/EntityLinkageManager.java:38-53`)
maintains a per-user singleton backed by `EntityEdgeDbHelper`. Its `getEntityLinkages()`
method (`:75-125`) resolves shortcut-to-app mappings in memory when possible. Otherwise,
`getEdgesFromDb()` (`:127-166`) runs a two-hop read-only SQLite expansion across contact,
shortcut, and app-package edge tables.

`EntityLinkageSyncManager`
(`frameworks/base/services/people/java/com/android/server/people/prediction/linkage/EntityLinkageSyncManager.java:58-245`)
keeps that database current per user. It registers a `ContentObserver`
(`ContactSyncObserver`) on `ContactsContract.Contacts.CONTENT_URI` and a
`LauncherApps.Callback` (`ShortcutSyncCallback`). After a five-second debounce
(`DEBOUNCE_DELAY_MS = 5000L`), it normalizes names, phone numbers, and email addresses. It
then writes changed contacts in 900-row batches (`CONTACT_BATCH_SIZE = 900`) and applies
per-package shortcut snapshots to `EntityLinkageManager`.

On the configuration side, `ServerConfigRegistry`
(`frameworks/base/services/people/java/com/android/server/people/prediction/config/ServerConfigRegistry.java:38-218`)
tracks per-UID `PeopleInferenceConfig` sessions in bounded LRU caches (`MAX_APPS = 10`,
`MAX_SESSIONS_PER_APP = 10`). It deduplicates custom `RankingSpec` instances through a
`WeakHashMap` interner pool. Its `getSessionConfig()`, `getRankingSpec()`, and `dump()`
methods (`:164-216`) resolve predefined specs through
`VanillaConfigs.getPredefinedRankingSpec()` and report active sessions in dumpsys output.

In `frameworks/base/core/java/android/app/people/`, four `@SystemApi` request
parcelables and matching AIDL declarations back this inference pipeline:

- `GetPeopleByIdRequest.aidl` (`GetPeopleByIdRequest.java:44-147`): Looks up up to 2,048
  `EntityId` keys using common `RequestParams`.
- `ListTopPeopleRequest.aidl` (`ListTopPeopleRequest.java:46-157`): Requests top-ranked
  `Entity` results with a default limit of 10 and a maximum of 10,000 (`MAX_LIMIT`).
- `PeopleEventReportRequest.aidl` (`PeopleEventReportRequest.java:39-150`): Reports
  `PeopleEvent` records bound to a `PeopleEventSessionId`.
- `PeopleInferenceConfig.aidl` (`PeopleInferenceConfig.java:38-142`): Associates a session
  identifier with a `RankingSpec`.

All four parcelables carry `@FlaggedApi(Flags.FLAG_ENABLE_PWM_SERVICE)`. The flag
`android.app.people.flags.enable_pwm_service`
(`frameworks/base/core/java/android/app/people/flags.aconfig:5`) currently has no enabled
override in `build/release/aconfig/`. `PeopleService.java` and `IPeopleManager.aidl` do
not yet expose the inference RPCs at runtime.

### 27.14.7 `DocumentsProvider` Subtree Search and SQLite Memory Trim

Two additional framework updates target document subtree queries and SQLite cache memory:

- **`DocumentsProvider` search-by-document API:** `DocumentsProvider` registers
  `MATCH_SEARCH_DOCUMENT` (`document/*/search`) and `MATCH_SEARCH_TREE`
  (`tree/*/document/*/search`) URI routes (`DocumentsProvider.java:210, 213`). When
  `android.provider.enable_documentsprovider_search_by_document_api`
  (`frameworks/base/core/java/android/provider/flags.aconfig:149`, `ENABLED` and
  `READ_ONLY` in `cp3a` and `trunk_staging`) is active, `query()`
  (`DocumentsProvider.java:1121-1131`) checks `enforceSearchByDocumentArguments()`
  (`:253-273`). That guard requires the parent to have `Document.MIME_TYPE_DIR` and
  `Document.FLAG_SUPPORTS_SUBTREE_SEARCH` (`1 << 18`, `DocumentsContract.java:741`). It then
  dispatches to `querySearchDocuments(String, Bundle, CancellationSignal)` or
  `querySearchDocuments(String, String, String[], CancellationSignal)` overrides
  (`DocumentsProvider.java:851-917`). Callers construct target URIs with
  `DocumentsContract.buildSearchDocumentsUri(Uri, String)`
  (`DocumentsContract.java:1360`).
- **SQLite memory release on trim:** `ActivityThread.handleTrimMemory()`
  (`frameworks/base/core/java/android/app/ActivityThread.java:8170-8173`) checks
  `android.database.sqlite.Flags.sqliteReleaseMemoryOnTrim()`
  (`frameworks/base/core/java/android/database/sqlite/flags.aconfig:30`, `ENABLED` and
  `READ_ONLY` in `cp4a` and `trunk_staging`). When `level >=
  ComponentCallbacks2.TRIM_MEMORY_BACKGROUND`, `ActivityThread` calls
  `SQLiteDatabase.releaseMemory()` after component trim callbacks run. This reclaims
  SQLite page-cache memory across backgrounded app and provider processes.

## 27.15 DownloadProvider, UserDictionaryProvider, and vCard

Beyond MediaStore, Contacts, Calendar, and Settings, AOSP ships specialized
providers and shared serialization libraries with distinct scheduling, backup,
and IPC patterns.

### 27.15.1 DownloadProvider Architecture and SAF Integration

`packages/providers/DownloadProvider/` implements the system `DownloadManager`
backend under process `android.process.media`
(`packages/providers/DownloadProvider/AndroidManifest.xml:70`).
`DownloadProvider` exposes the `downloads` authority with path permissions for
`/my_downloads`, `/all_downloads`, and legacy `/download`
(`AndroidManifest.xml:79-97`, `DownloadProvider.java:130-141`).
When an app enqueues a download, `DownloadProvider.insert()` validates columns,
grants URI permissions to the caller, inserts a `downloads` SQLite row, and
calls `Helpers.scheduleJob()` (`DownloadProvider.java:790-961`).

Modern AOSP replaced the legacy `DownloadService` with `JobScheduler` dispatch
through `DownloadJobService` (`DownloadJobService.java:41-138`):

- **Job constraint mapping:** `Helpers.scheduleJob()` (`Helpers.java:152-246`)
  cancels any prior job for that download ID and builds a `JobInfo` targeting
  `DownloadJobService`.
  It promotes visible downloads to user-initiated data-transfer jobs when
  eligible, attaches backoff latency, and sets network constraints.
  It then calls `scheduler.scheduleAsPackage()` to attribute work to the caller.
- **Worker thread execution:** `DownloadJobService.onStartJob()`
  (`DownloadJobService.java:61-95`) loads `DownloadInfo`, satisfies the
  user-initiated notification handshake when `Flags.ensureUijNotification()` is
  active, and starts a `DownloadThread`.
- **Network transfer and retry:** `DownloadThread.run()` and
  `executeDownload()` (`DownloadThread.java:273-470`) bind to the caller's
  `Network` and tag sockets with the caller's UID via `TrafficStats`.
  They open HTTP connections (using `HttpEngine` when enabled without
  per-domain trust config) and enforce cleartext and per-package `SSLContext`
  policy.
  Retryable failures reschedule through `jobFinishedInternal()`.

`DownloadStorageProvider` (`DownloadStorageProvider.java:86-378`) exposes the
`com.android.providers.downloads.documents` Storage Access Framework root.
As noted in Section 27.14.3, `DownloadStorageProvider` extends
`FileSystemProvider` and merges rows from `DownloadManager`, MediaStore
downloads, and raw files under `Environment.DIRECTORY_DOWNLOADS`.
Section 27.14.3 covers its QPR2 `ACCESS_LOCAL_NETWORK`,
`USE_LOOPBACK_INTERFACE`, and `network_security_config.xml` updates.

### 27.15.2 UserDictionaryProvider and Backup

`packages/providers/UserDictionaryProvider/` stores custom keyboard words and
shortcuts in `user_dict.db` (`words` table) under the `user_dictionary`
authority (`packages/providers/UserDictionaryProvider/AndroidManifest.xml:31-33`,
`UserDictionaryProvider.java:50-139`).
It runs in `android.process.acore` and matches `/words` and `/words/#` URIs
with columns `word`, `frequency`, `locale`, `appid`, and `shortcut`.

Although its `<provider>` entry sets `android:exported="true"`,
`canCallerAccessUserDictionary()` (`UserDictionaryProvider.java:316-351`) gates
every `query()`, `insert()`, `update()`, and `delete()`.
Only `SYSTEM_UID`, `ROOT_UID`, the provider's own UID, or packages matching an
enabled IME (`InputMethodManager.getEnabledInputMethodList()`) or spell checker
(`TextServicesManager.getEnabledSpellCheckers()`) gain access.
Unauthorized queries receive an empty `MatrixCursor`.
Mutations notify content observers and trigger `BackupManager.dataChanged()`
(`UserDictionaryProvider.java:250-251, 282-283, 311-312`).
`DictionaryBackupAgent` (`DictionaryBackupAgent.java:50-106`) extends
`BackupAgentHelper` to GZIP-compress the word table under key `"userdictionary"`
and restore rows on device setup.

### 27.15.3 vCard Serialization Library (`frameworks/opt/vcard/`)

`frameworks/opt/vcard/` builds the `com.android.vcard` Java library
(`frameworks/opt/vcard/Android.bp:19-29`), available both to the platform and
to the `com.android.bt` Bluetooth APEX.
`ContactsProvider2` uses `VCardComposer` (`VCardComposer.java:94-159`) for
`text/x-vcard` exports (Section 27.4.14).
Meanwhile, the Bluetooth Phone Book Access Profile (PBAP) and MAP clients parse
and build contact payloads with `VCardParser` and `VCardEntry`
(`PbapPhonebook.java:21-29`, `PbapClientContactsStorage.java:37-38`).

Three core types anchor the library:

- **`VCardParser`:** (`VCardParser.java:23-92`) Defines streaming `parse()` and
  `parseOne()` methods backed by version-specific implementations
  (`VCardParser_V21`, `VCardParser_V30`, `VCardParser_V40`) that emit callbacks
  to a `VCardInterpreter`.
- **`VCardEntry`:** (`VCardEntry.java:68-159`) Collects parsed `VCardProperty`
  objects (`NAME`, `PHONE`, `EMAIL`, `PHOTO`, `ORGANIZATION`, and related
  `EntryElement` subtypes), consolidates display names, and generates
  `ContentProviderOperation` batches for `ContactsContract`.
- **`VCardComposer`:** (`VCardComposer.java:94-159`) Queries
  `ContactsContract` via `EntityIterator` and delegates formatting to
  `VCardBuilder` across vCard 2.1, 3.0, 4.0, and carrier variants.

## 27.16 Try It Yourself

This section provides hands-on exercises for exploring content providers
on an AOSP build or emulator.

### 27.16.1 Querying MediaStore from the Shell

Use `content` shell command to query MediaProvider:

```bash
# List all images on external storage
adb shell content query --uri content://media/external/images/media \
    --projection _id:_display_name:mime_type:_size

# Query a specific image by ID
adb shell content query --uri content://media/external/images/media/42

# List all audio files
adb shell content query --uri content://media/external/audio/media \
    --projection _id:title:artist:album:duration

# List attached volumes
adb shell content query --uri content://media/

# Query the legacy FAT volume ID (a one-row "fsid" cursor, hard-coded to -1)
adb shell content query --uri content://media/external/fs_id
```

### 27.16.2 Reading and Writing Settings

```bash
# Read a system setting
adb shell settings get system screen_brightness

# Write a system setting
adb shell settings put system screen_brightness 128

# Read a secure setting
adb shell settings get secure default_input_method

# Read a global setting
adb shell settings get global airplane_mode_on

# List all settings in a namespace
adb shell settings list system
adb shell settings list secure
adb shell settings list global
```

### 27.16.3 Querying Contacts

```bash
# List all contacts
adb shell content query --uri content://com.android.contacts/contacts \
    --projection display_name

# List raw contacts
adb shell content query --uri content://com.android.contacts/raw_contacts \
    --projection _id:display_name_primary:account_name:account_type

# List all phone numbers
adb shell content query --uri content://com.android.contacts/data \
    --where "mimetype='vnd.android.cursor.item/phone_v2'"
```

### 27.16.4 Querying Calendar Events

```bash
# List all calendars
adb shell content query --uri content://com.android.calendar/calendars \
    --projection _id:name:account_name:account_type

# List events
adb shell content query --uri content://com.android.calendar/events \
    --projection _id:title:dtstart:dtend:calendar_id
```

### 27.16.5 Inserting and Deleting Content

```bash
# Insert a new contact (raw contact + data)
adb shell content insert --uri content://com.android.contacts/raw_contacts \
    --bind account_type:s: --bind account_name:s:

# The above returns a URI like content://com.android.contacts/raw_contacts/1
# Then insert a name data row:
adb shell content insert --uri content://com.android.contacts/data \
    --bind raw_contact_id:i:1 \
    --bind mimetype:s:vnd.android.cursor.item/name \
    --bind data1:s:"Test User"

# Delete a contact
adb shell content delete --uri content://com.android.contacts/raw_contacts/1
```

### 27.16.6 Observing Content Changes

The `content` shell tool has no `observe` subcommand (its subcommands are
`insert`, `update`, `delete`, `query`, `call`, `read`, `write`, and
`gettype`).  To watch change notifications, register a
`ContentObserver` from code, for example in a small test app:

```java
getContentResolver().registerContentObserver(
        MediaStore.Files.getContentUri("external"),
        /* notifyForDescendants= */ true,
        new ContentObserver(new Handler(Looper.getMainLooper())) {
            @Override
            public void onChange(boolean selfChange, Uri uri) {
                Log.d("ObserverDemo", "Changed: " + uri);
            }
        });
```

Then trigger a change from the shell and watch the log:

```bash
# Take a screenshot to create a new media file and trigger a scan:
adb shell screencap /sdcard/Pictures/test_observe.png
adb shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE \
    -d file:///sdcard/Pictures/test_observe.png

# The observer's onChange() logs the changed URI:
adb logcat -s ObserverDemo
```

### 27.16.7 Dumping Provider State

```bash
# Dump MediaProvider state
adb shell dumpsys activity provider com.android.providers.media.MediaProvider

# Dump SettingsProvider state
adb shell dumpsys activity provider com.android.providers.settings/.SettingsProvider

# Dump ContactsProvider state
adb shell dumpsys activity provider com.android.providers.contacts/.ContactsProvider2
```

### 27.16.8 Examining the SAF

```bash
# List DocumentsProvider roots
adb shell content query \
    --uri content://com.android.externalstorage.documents/root

# List children of a root
adb shell content query \
    --uri content://com.android.externalstorage.documents/document/primary%3A/children
```

### 27.16.9 Writing a Minimal ContentProvider

Create a simple provider to understand the lifecycle:

```java
public class NoteProvider extends ContentProvider {
    private static final String AUTHORITY = "com.example.notes";
    private static final Uri CONTENT_URI = Uri.parse("content://" + AUTHORITY + "/notes");
    private static final int NOTES = 1;
    private static final int NOTES_ID = 2;

    private static final UriMatcher sMatcher = new UriMatcher(UriMatcher.NO_MATCH);
    static {
        sMatcher.addURI(AUTHORITY, "notes", NOTES);
        sMatcher.addURI(AUTHORITY, "notes/#", NOTES_ID);
    }

    private SQLiteDatabase mDb;

    @Override
    public boolean onCreate() {
        SQLiteOpenHelper helper = new SQLiteOpenHelper(getContext(), "notes.db", null, 1) {
            @Override
            public void onCreate(SQLiteDatabase db) {
                db.execSQL("CREATE TABLE notes (_id INTEGER PRIMARY KEY, title TEXT, body TEXT)");
            }
            @Override
            public void onUpgrade(SQLiteDatabase db, int old, int neo) { }
        };
        mDb = helper.getWritableDatabase();
        return mDb != null;
    }

    @Override
    public Cursor query(Uri uri, String[] proj, String sel, String[] args, String order) {
        SQLiteQueryBuilder qb = new SQLiteQueryBuilder();
        qb.setTables("notes");
        switch (sMatcher.match(uri)) {
            case NOTES_ID:
                qb.appendWhere("_id=" + uri.getLastPathSegment());
                break;
        }
        Cursor c = qb.query(mDb, proj, sel, args, null, null, order);
        c.setNotificationUri(getContext().getContentResolver(), uri);
        return c;
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        long id = mDb.insert("notes", null, values);
        Uri result = ContentUris.withAppendedId(CONTENT_URI, id);
        getContext().getContentResolver().notifyChange(result, null);
        return result;
    }

    @Override
    public int update(Uri uri, ContentValues values, String sel, String[] args) {
        int count;
        switch (sMatcher.match(uri)) {
            case NOTES_ID:
                count = mDb.update("notes", values,
                    "_id=" + uri.getLastPathSegment(), null);
                break;
            default:
                count = mDb.update("notes", values, sel, args);
        }
        getContext().getContentResolver().notifyChange(uri, null);
        return count;
    }

    @Override
    public int delete(Uri uri, String sel, String[] args) {
        int count;
        switch (sMatcher.match(uri)) {
            case NOTES_ID:
                count = mDb.delete("notes",
                    "_id=" + uri.getLastPathSegment(), null);
                break;
            default:
                count = mDb.delete("notes", sel, args);
        }
        getContext().getContentResolver().notifyChange(uri, null);
        return count;
    }

    @Override
    public String getType(Uri uri) {
        switch (sMatcher.match(uri)) {
            case NOTES:    return "vnd.android.cursor.dir/vnd.example.note";
            case NOTES_ID: return "vnd.android.cursor.item/vnd.example.note";
            default:       return null;
        }
    }
}
```

Register in AndroidManifest.xml:

```xml
<provider
    android:name=".NoteProvider"
    android:authorities="com.example.notes"
    android:exported="true"
    android:readPermission="com.example.READ_NOTES"
    android:writePermission="com.example.WRITE_NOTES"
    android:grantUriPermissions="true" />
```

### 27.16.10 Tracing Provider IPC

Use system tracing to observe content provider Binder calls:

```bash
# Start a trace capturing activity manager and binder tags
adb shell atrace -t 10 -b 4096 am binder_driver -o /data/local/tmp/cp_trace.ctrace

# While tracing, perform some queries:
adb shell content query --uri content://settings/system/screen_brightness

# Pull and open the trace
adb pull /data/local/tmp/cp_trace.ctrace
# Open in https://ui.perfetto.dev/
```

In the trace, you will see:

1. The `query` transaction on the caller's thread
2. The corresponding `onTransact(QUERY_TRANSACTION)` on the provider's Binder
   thread
3. The actual SQLite query (if the provider uses SQLite)
4. The cursor serialization back across Binder

### 27.16.11 Inspecting Provider Databases

On a userdebug/eng build, you can directly examine provider databases:

```bash
# MediaProvider database
adb shell sqlite3 /data/data/com.android.providers.media.module/databases/external.db \
    ".schema files"

# ContactsProvider database
adb shell sqlite3 /data/data/com.android.providers.contacts/databases/contacts2.db \
    ".tables"

# CalendarProvider database
adb shell sqlite3 /data/data/com.android.providers.calendar/databases/calendar.db \
    "SELECT name FROM sqlite_master WHERE type='table'"
```

### 27.16.12 Performance Testing

Measure content provider query latency:

```bash
# Time a MediaStore query
adb shell "time content query --uri content://media/external/images/media \
    --projection _id --sort '_id ASC LIMIT 100'"

# Benchmark SettingsProvider (call-based fast path)
adb shell "time settings get system screen_brightness"

# Compare with a direct ContentResolver query (much slower for Settings)
adb shell "time content query --uri content://settings/system \
    --where 'name=\"screen_brightness\"'"
```

You will observe that `settings get` (which uses the `call()` path) is
significantly faster than the query path, validating SettingsProvider's
architectural choice.

---

## Summary

This chapter traced the content provider mechanism from its architectural
foundations to its concrete implementations.  The key takeaways:

1. **ContentProvider is a Binder service** -- The `Transport` inner class
   extends `ContentProviderNative`, making every provider a Binder stub that
   handles IPC transparently.

2. **ContentResolver is the single entry point** -- All data access goes
   through `ContentResolver`, which resolves authorities, manages provider
   lifecycles, and handles stable/unstable references.

3. **The URI scheme is the addressing model** -- The `content://` URI scheme,
   with authorities and path segments, addresses any data source in a uniform
   way.  Sources range from SQLite databases to cloud storage.

4. **Change notifications are built in** -- The `ContentObserver` mechanism
   provides efficient, URI-scoped change notifications that drive reactive
   UI patterns through `CursorLoader` and similar constructs.

5. **System providers are highly specialized** -- MediaProvider,
   ContactsProvider (three-tier aggregation model), CalendarProvider (recurrence
   expansion), and SettingsProvider (call-based fast path with generation
   tracking) each solve distinct problems.  They share the common
   ContentProvider framework.

6. **The permission model is layered** -- Provider-level permissions, path
   permissions, URI grants, AppOps, and attribution sources work together to
   provide both broad and fine-grained access control.

7. **Android 17 hardened the edges, not the core** -- The framework gained
   file-open mode sanitization in `Transport` (truncate/append bits dropped
   without write).  It also gained a cancellation-aware ANR contract for
   `ContentProviderClient` (`setDetectNotRespondingOnCancel`).  The
   remote-call boilerplate of that client got an internal refactor.
   `Secure`/`System` settings gained a documented device-aware path.

8. **Android 17 QPR2 expanded system providers** -- `ContactsProvider` added
   `PeopleProvider` (`PeopleContract` and `PeopleContractInternal`), `COLOR`/`COLOR_FLAGS`
   columns, and programmatic `onCreate()` permission checks with `MANAGE_CONTACTS` fallback.
   `ContactsPicker` migrated to `MANAGE_CONTACTS` and hardened forwarding.
   `DownloadProvider` added `ACCESS_LOCAL_NETWORK`, `USE_LOOPBACK_INTERFACE`,
   and a network security config. `MediaProvider` added `queryDeletedFiles()`,
   `HAS_GAIN_MAP`, and `Signature` inside its APEX. `DocumentsUI` added
   `HomeScreenFileOperationProvider` and async query sequence numbers while
   coexisting with the off-by-default `packages/modules/Files` module.
   `DocumentsProvider` gained subtree search (`enable_documentsprovider_search_by_document_api`),
   `ActivityThread` gained `sqlite_release_memory_on_trim`, and `PeopleService` added
   entity-linkage sync and `enable_pwm_service` inference parcelables.

### Key Source Files Referenced

| File | Description |
|------|-------------|
| `frameworks/base/core/java/android/content/ContentProvider.java` | Abstract base class |
| `frameworks/base/core/java/android/content/ContentResolver.java` | Client-side facade |
| `frameworks/base/core/java/android/content/ContentProviderNative.java` | Binder stub |
| `frameworks/base/core/java/android/content/ContentProviderClient.java` | Per-authority client with ANR detection |
| `frameworks/base/core/java/android/content/IContentProvider.java` | IPC interface |
| `frameworks/base/core/java/android/database/ContentObserver.java` | Change observer |
| `frameworks/base/core/java/android/database/CursorWindow.java` | Shared-memory cursor window |
| `frameworks/base/core/java/android/provider/DocumentsProvider.java` | SAF base class |
| `frameworks/base/core/java/android/provider/DocumentsContract.java` | SAF contract constants |
| `frameworks/base/core/java/android/provider/PeopleContract.java` | PeopleProvider contract |
| `frameworks/base/core/java/android/provider/PeopleContractInternal.java` | PeopleProvider IPC URI and sub-query validator |
| `frameworks/base/core/java/android/app/ActivityThread.java` | Process trim handler releasing SQLite cache memory |
| `frameworks/base/core/java/android/app/people/PeopleInferenceConfig.aidl` | PWM inference request and config parcelables |
| `frameworks/base/services/people/java/.../linkage/EntityLinkageManager.java` | Contact and shortcut entity-linkage graph |
| `frameworks/base/services/people/java/.../linkage/EntityLinkageSyncManager.java` | Debounced contacts and shortcuts sync |
| `frameworks/base/services/people/java/.../config/ServerConfigRegistry.java` | Per-UID inference session config cache |
| `frameworks/base/core/java/android/provider/ContactsPickerSessionContract.java` | System contacts picker contract |
| `packages/providers/MediaProvider/src/.../MediaProvider.java` | MediaStore implementation |
| `packages/providers/MediaProvider/src/.../LocalUriMatcher.java` | Media URI routing |
| `packages/providers/MediaProvider/src/.../MediaVolume.java` | Volume representation |
| `packages/providers/MediaProvider/src/.../scan/ModernMediaScanner.java` | Media file scanner |
| `packages/providers/MediaProvider/src/.../DeletedFilesHelper.java` | Deleted-files tracking helper |
| `packages/providers/MediaProvider/src/.../util/GainmapUtils.java` | Image gain-map header detector |
| `packages/providers/MediaProvider/signature/src/.../SignatureProvider.kt` | APEX-bundled signature content provider |
| `packages/providers/ContactsProvider/src/.../ContactsProvider2.java` | Contacts implementation |
| `packages/providers/ContactsProvider/src/.../people/PeopleProvider.java` | People directory hub provider |
| `packages/providers/ContactsProvider/src/.../aggregation/AbstractContactAggregator.java` | Contact aggregation base |
| `packages/providers/ContactsProvider/src/.../aggregation/ContactAggregator2.java` | Modern aggregation algorithm |
| `packages/providers/DownloadProvider/src/.../DownloadStorageProvider.java` | Downloads SAF provider |
| `packages/providers/DownloadProvider/src/.../DownloadProvider.java` | Core downloads content provider and JobScheduler trigger |
| `packages/providers/DownloadProvider/src/.../DownloadJobService.java` | `JobService` hosting active `DownloadThread` workers |
| `packages/providers/DownloadProvider/src/.../DownloadThread.java` | Per-download HTTP transfer and retry worker |
| `packages/providers/DownloadProvider/src/.../Helpers.java` | `JobScheduler` job builder and constraint helper |
| `packages/providers/UserDictionaryProvider/src/.../UserDictionaryProvider.java` | `user_dictionary` provider gated to enabled IMEs and spell checkers |
| `packages/providers/UserDictionaryProvider/src/.../DictionaryBackupAgent.java` | GZIP backup agent for user dictionary words |
| `frameworks/opt/vcard/java/com/android/vcard/VCardParser.java` | Streaming vCard parser abstraction (`com.android.vcard`) |
| `frameworks/opt/vcard/java/com/android/vcard/VCardComposer.java` | `ContactsContract` to vCard serializer |
| `frameworks/opt/vcard/java/com/android/vcard/VCardEntry.java` | In-memory vCard record and `ContentProviderOperation` builder |
| `packages/apps/DocumentsUI/src/.../provider/HomeScreenFileOperationProvider.kt` | Launcher3 home-screen file-op bridge |
| `packages/providers/CalendarProvider/src/.../CalendarProvider2.java` | Calendar implementation |
| `frameworks/base/packages/SettingsProvider/src/.../SettingsProvider.java` | Settings implementation |
| `frameworks/base/packages/SettingsProvider/src/.../SettingsState.java` | Settings persistence |
| `frameworks/base/packages/SettingsProvider/src/.../GenerationRegistry.java` | Cache invalidation |
| `packages/providers/PartnerBookmarksProvider/src/.../PartnerBookmarksProvider.java` | Read-only OEM bookmarks provider |
