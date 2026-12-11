# Chapter 63: Print Services

Android's printing framework provides a complete system for discovering printers,
rendering documents, spooling print jobs, and delivering them to physical or
virtual printers. The framework uses a layered architecture. A system service
(`PrintManagerService`) manages per-user state and coordinates between
applications. A print spooler process manages the print queue. Pluggable print
services handle communication with specific printers or protocols.

This chapter examines the printing framework from the public API through the
system service internals. It covers the print job lifecycle, document rendering,
printer discovery, and the spooler architecture.

---

## 63.1 Architecture Overview

The printing framework is organized into four major layers:

```mermaid
graph TB
    subgraph "Application Layer"
        APP["Application"]
        PM["PrintManager<br/>(client API)"]
        PDA["PrintDocumentAdapter<br/>(content provider)"]
    end

    subgraph "System Service Layer"
        PMS["PrintManagerService<br/>(SystemService)"]
        PMI["PrintManagerImpl<br/>(IPrintManager.Stub)"]
        US["UserState<br/>(per-user state)"]
    end

    subgraph "Spooler Layer"
        RPS["RemotePrintSpooler<br/>(proxy)"]
        SPOOLER["PrintSpooler<br/>(com.android.printspooler)"]
    end

    subgraph "Print Service Layer"
        RPSS["RemotePrintService<br/>(proxy)"]
        PS["PrintService<br/>(plugin)"]
        PDS["PrinterDiscoverySession"]
    end

    subgraph "Hardware / Output"
        PRINTER["Physical Printer"]
        PDF["PDF Output"]
    end

    APP --> PM
    APP --> PDA
    PM -->|"Binder IPC"| PMI
    PMI --> US
    US --> RPS
    US --> RPSS
    RPS -->|"bind service"| SPOOLER
    RPSS -->|"bind service"| PS
    PS --> PDS
    PS --> PRINTER
    SPOOLER --> PDF
```

**Key source files:**

| File | Path | Purpose |
|------|------|---------|
| `PrintManager.java` | `frameworks/base/core/java/android/print/` | Client-facing API |
| `PrintDocumentAdapter.java` | Same directory | App document rendering contract |
| `PrintJobInfo.java` | Same directory | Print job state representation |
| `PrintJob.java` | Same directory | Print job handle for apps |
| `PrintAttributes.java` | Same directory | Page size, margins, color mode |
| `PrinterInfo.java` | Same directory | Printer description (name, status, capabilities, setup intent) |
| `flags/flags.aconfig` | Same directory | `android.print.flags` aconfig declarations |
| `PrintedPdfDocument.java` | `frameworks/base/core/java/android/print/pdf/` | PDF rendering helper |
| `PrintService.java` | `frameworks/base/core/java/android/printservice/` | Print service plugin base class |
| `PrinterDiscoverySession.java` | Same directory | Printer discovery lifecycle |
| `PrintManagerService.java` | `frameworks/base/services/print/java/com/android/server/print/` | System service entry point |
| `UserState.java` | Same directory | Per-user print state management |
| `PrintUserStateStore.java` | Same directory | Persistent per-user print cleanup state in `system_ce` |
| `RemotePrintSpooler.java` | Same directory | Spooler process proxy |
| `RemotePrintService.java` | Same directory | Print service process proxy |
| `PrintSpoolerService.java` | `frameworks/base/packages/PrintSpooler/src/com/android/printspooler/model/` | Spooler-process job store |
| `flags/flags.aconfig` | `frameworks/base/packages/PrintSpooler/` | `com.android.printspooler.flags` aconfig declarations |

---

## 63.2 PrintManager -- The Client API

`PrintManager` is the system service accessor for printing capabilities. It
is annotated as a `@SystemService` and requires `PackageManager.FEATURE_PRINTING`:

```java
// frameworks/base/core/java/android/print/PrintManager.java
@SystemService(Context.PRINT_SERVICE)
@RequiresFeature(PackageManager.FEATURE_PRINTING)
public final class PrintManager {
    public static final String PRINT_SPOOLER_PACKAGE_NAME = "com.android.printspooler";
```

### 63.2.1 Starting a Print Job

An application initiates printing by calling `PrintManager.print()` from an
Activity:

```java
// Application code
PrintManager printManager = (PrintManager) getSystemService(Context.PRINT_SERVICE);
PrintJob job = printManager.print("My Document", new MyPrintDocumentAdapter(), null);
```

The `print()` method:

1. Creates a `PrintDocumentAdapterDelegate` proxy for cross-process communication
2. Sends the print request to `PrintManagerImpl` via Binder IPC
3. Reads the `IntentSender` the system returns under `EXTRA_PRINT_DIALOG_INTENT`
   and starts the print UI (from the `com.android.printspooler` package) with it
4. Returns a `PrintJob` handle for tracking state, or `null` if printing is
   unavailable

The Android 17 implementation hardens this path. `print()` builds an
`ActivityOptions` with
`MODE_BACKGROUND_ACTIVITY_START_ALLOWED` so the spooler dialog is allowed to
launch from the print request. It now catches `ActivityNotFoundException` when
the dialog activity cannot be resolved. In that case it returns `null` (the
documented failure mode) instead of leaking the exception to the caller:

```java
// frameworks/base/core/java/android/print/PrintManager.java
try {
    ActivityOptions activityOptions = ActivityOptions.makeBasic()
            .setPendingIntentBackgroundActivityStartMode(
                    ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED);
    mContext.startIntentSender(intent, null, 0, 0, 0, activityOptions.toBundle());
    return new PrintJob(printJob, this);
} catch (SendIntentException sie) {
    Log.e(LOG_TAG, "Couldn't start print job config activity.", sie);
} catch (ActivityNotFoundException anfe) {
    Log.e(LOG_TAG, "Print preview activity not found: ", anfe);
}
return null;
```

### 63.2.2 Querying Print Jobs

Applications can query their own print jobs (but not those of other apps):

```java
// Get all print jobs for this app
List<PrintJob> jobs = printManager.getPrintJobs();

// Check specific job state
for (PrintJob job : jobs) {
    PrintJobInfo info = job.getInfo();
    if (info.getState() == PrintJobInfo.STATE_COMPLETED) {
        // Job finished successfully
    }
}
```

### 63.2.3 Print Job State Change Listeners

Apps can register for state change notifications:

```java
// frameworks/base/core/java/android/print/PrintManager.java
private static final int MSG_NOTIFY_PRINT_JOB_STATE_CHANGED = 1;
```

The listener mechanism uses a handler-based callback to deliver state changes
on the main thread.

### 63.2.4 Service Selection Constants

```java
// frameworks/base/core/java/android/print/PrintManager.java
public static final int ENABLED_SERVICES = 1 << 0;
public static final int DISABLED_SERVICES = 1 << 1;
public static final int ALL_SERVICES = ENABLED_SERVICES | DISABLED_SERVICES;
```

These constants are used by system-level callers to query which print services
are currently enabled or disabled in Settings.

---

## 63.3 PrintDocumentAdapter -- The Rendering Contract

`PrintDocumentAdapter` is the abstract class that applications implement to
provide content for printing. It defines a strict lifecycle contract between
the application and the print framework.

### 63.3.1 Lifecycle

```mermaid
stateDiagram-v2
    [*] --> onStart: Print initiated
    onStart --> onLayout: Print attributes provided
    onLayout --> onWrite: Layout done, content changed
    onLayout --> onLayout: Attributes changed
    onWrite --> onLayout: Attributes changed
    onWrite --> onFinish: All pages written
    onLayout --> onFinish: User cancels
    onFinish --> [*]: Resources released
```

The lifecycle callbacks:

```java
// frameworks/base/core/java/android/print/PrintDocumentAdapter.java
public abstract class PrintDocumentAdapter {
    public static final String EXTRA_PRINT_PREVIEW = "EXTRA_PRINT_PREVIEW";

    // 1. Called once when printing starts
    public void onStart() { /* stub */ }

    // 2. Called when print attributes change (page size, density, etc.)
    public abstract void onLayout(PrintAttributes oldAttributes,
            PrintAttributes newAttributes,
            CancellationSignal cancellationSignal,
            LayoutResultCallback callback,
            Bundle extras);

    // 3. Called to render specific pages as PDF
    public abstract void onWrite(PageRange[] pages,
            ParcelFileDescriptor destination,
            CancellationSignal cancellationSignal,
            WriteResultCallback callback);

    // 4. Called once when printing finishes
    public void onFinish() { /* stub */ }
}
```

### 63.3.2 The Layout-Write Protocol

The interaction between the system and the adapter follows a callback protocol:

```mermaid
sequenceDiagram
    participant System as Print System
    participant Adapter as PrintDocumentAdapter
    participant Callback as LayoutResultCallback

    System->>Adapter: onStart()
    System->>Adapter: onLayout(oldAttrs, newAttrs, cancel, callback, extras)

    alt Layout succeeds
        Adapter->>Callback: onLayoutFinished(info, contentChanged=true)
        System->>Adapter: onWrite(pages, fd, cancel, writeCallback)
        Note over Adapter: Render pages as PDF to fd
        Adapter->>System: writeCallback.onWriteFinished(writtenPages)
    else Layout fails
        Adapter->>Callback: onLayoutFailed("reason")
    else Layout cancelled
        Adapter->>Callback: onLayoutCancelled()
    end

    System->>Adapter: onFinish()
```

Key rules:

- `onLayout()` is **not** complete until one callback method is invoked
- `onWrite()` is **not** complete until one callback method is invoked
- No other lifecycle method will be called until the current one completes
- The adapter **must** close the `ParcelFileDescriptor` passed to `onWrite()`
- The `extras` bundle contains `EXTRA_PRINT_PREVIEW` to indicate preview mode

### 63.3.3 Cancellation

The `CancellationSignal` parameter allows the system to request cancellation:

```java
cancellationSignal.setOnCancelListener(new OnCancelListener() {
    @Override
    public void onCancel() {
        // Stop layout or write work
    }
});
```

This is important when the user changes print options during an ongoing
layout -- the system cancels the current layout and requests a new one.

### 63.3.4 PrintDocumentInfo

After layout, the adapter reports document metadata:

```java
PrintDocumentInfo info = new PrintDocumentInfo.Builder("document.pdf")
        .setContentType(PrintDocumentInfo.CONTENT_TYPE_DOCUMENT)
        .setPageCount(pageCount)
        .build();
callback.onLayoutFinished(info, contentChanged);
```

The `contentChanged` flag is critical: if `false`, the system can reuse
previously rendered pages and skip the `onWrite()` call.

---

## 63.4 Print Job Lifecycle

A print job transitions through seven states, tracked by `PrintJobInfo`:

### 63.4.1 State Constants

```java
// frameworks/base/core/java/android/print/PrintJobInfo.java
public static final int STATE_CREATED = 1;   // Being created in print UI
public static final int STATE_QUEUED = 2;    // Ready for processing
public static final int STATE_STARTED = 3;   // Being printed
public static final int STATE_BLOCKED = 4;   // Temporarily blocked
public static final int STATE_COMPLETED = 5; // Successfully printed (terminal)
public static final int STATE_FAILED = 6;    // Printing failed
public static final int STATE_CANCELED = 7;  // Canceled (terminal)
```

### 63.4.2 State Machine

```mermaid
stateDiagram-v2
    [*] --> CREATED: print called
    CREATED --> QUEUED: User confirms<br/>in print UI

    QUEUED --> STARTED: PrintService starts<br/>processing
    QUEUED --> FAILED: Processing fails
    QUEUED --> CANCELED: User cancels

    STARTED --> COMPLETED: Print succeeds
    STARTED --> FAILED: Print fails
    STARTED --> CANCELED: User cancels
    STARTED --> BLOCKED: Printer problem<br/>paper jam, etc.

    BLOCKED --> STARTED: Problem resolved
    BLOCKED --> FAILED: Unrecoverable
    BLOCKED --> CANCELED: User cancels

    FAILED --> QUEUED: Restart
    FAILED --> CANCELED: User cancels

    COMPLETED --> [*]
    CANCELED --> [*]
```

### 63.4.3 Internal State Groupings

The system uses aggregate state constants for filtering:

| Constant | States Included | Purpose |
|----------|----------------|---------|
| `STATE_ANY` | All states | No filtering |
| `STATE_ANY_VISIBLE_TO_CLIENTS` | In practice only `BLOCKED` (see below) | Visible to the creating app |
| `STATE_ANY_ACTIVE` | `CREATED`, `QUEUED`, `STARTED`, `BLOCKED` | Non-terminal states |
| `STATE_ANY_SCHEDULED` | `QUEUED`, `STARTED`, `BLOCKED` | Delivered to print service |

The `STATE_ANY_VISIBLE_TO_CLIENTS` filter is consumed in a single place,
`PrintSpoolerService.isStateVisibleToUser()`. That method requires
`isActiveState(state)` (`CREATED`, `QUEUED`, `STARTED`, or `BLOCKED`) *and* one
of `FAILED`, `COMPLETED`, `CANCELED`, or `BLOCKED`. The intersection of those
two conditions is just `STATE_BLOCKED` -- not "all states except `CREATED`" as
the name might suggest.

### 63.4.4 PrintJob Wrapper

The `PrintJob` class provides a convenient wrapper for applications:

```java
// frameworks/base/core/java/android/print/PrintJob.java
public final class PrintJob {
    private final @NonNull PrintManager mPrintManager;
    private @NonNull PrintJobInfo mCachedInfo;

    public void cancel() {
        final int state = getInfo().getState();
        if (state == PrintJobInfo.STATE_QUEUED
                || state == PrintJobInfo.STATE_STARTED
                || state == PrintJobInfo.STATE_BLOCKED
                || state == PrintJobInfo.STATE_FAILED) {
            mPrintManager.cancelPrintJob(mCachedInfo.getId());
        }
    }
```

The cached `PrintJobInfo` is refreshed on each `getInfo()` call for active
jobs but returned directly for terminal states (completed/canceled), since
those cannot change.

---

## 63.5 PrintAttributes -- Describing Print Output

`PrintAttributes` encapsulates how content should be formatted for printing:

### 63.5.1 Media Size

Media sizes define page dimensions using the standard `MediaSize` class:

```java
// frameworks/base/core/java/android/print/PrintAttributes.java
// Standard sizes include:
MediaSize.ISO_A4       // 210 x 297mm
MediaSize.NA_LETTER    // 8.5 x 11 inches
MediaSize.NA_LEGAL     // 8.5 x 14 inches
MediaSize.JIS_B5       // 182 x 257mm
```

Sizes are stored in mils (thousandths of an inch) internally.

### 63.5.2 Color and Duplex Modes

```java
// Color modes
public static final int COLOR_MODE_MONOCHROME = 1; // Black & white
public static final int COLOR_MODE_COLOR = 2;      // Full color

// Duplex modes
public static final int DUPLEX_MODE_NONE = 1;       // Single-sided
public static final int DUPLEX_MODE_LONG_EDGE = 2;  // Book-style
public static final int DUPLEX_MODE_SHORT_EDGE = 4;  // Notepad-style
```

### 63.5.3 Resolution and Margins

`Resolution` defines DPI (dots per inch) for horizontal and vertical axes.
`Margins` define minimum margins in mils on all four sides.

---

## 63.6 PDF Rendering with PrintedPdfDocument

`PrintedPdfDocument` is a helper class that simplifies creating PDF output
from Android's Canvas-based graphics API:

```java
// frameworks/base/core/java/android/print/pdf/PrintedPdfDocument.java
public class PrintedPdfDocument extends PdfDocument {
    private static final int MILS_PER_INCH = 1000;
    private static final int POINTS_IN_INCH = 72;

    private final int mPageWidth;
    private final int mPageHeight;
    private final Rect mContentRect;
```

### 63.6.1 Coordinate System

The class converts between three coordinate systems:

```mermaid
flowchart LR
    subgraph "Input"
        MILS["PrintAttributes<br/>(mils: 1/1000 inch)"]
    end

    subgraph "Conversion"
        CALC["mils / 1000 * 72<br/>= PDF points"]
    end

    subgraph "Output"
        POINTS["PdfDocument<br/>(points: 1/72 inch)"]
    end

    MILS --> CALC --> POINTS
```

For an 8.5 x 11 inch letter page:

- Width: 8500 mils -> 612 points
- Height: 11000 mils -> 792 points

### 63.6.2 Usage Pattern

```java
// Typical implementation in a PrintDocumentAdapter
@Override
public void onWrite(PageRange[] pages, ParcelFileDescriptor destination,
        CancellationSignal cancel, WriteResultCallback callback) {

    PrintedPdfDocument document = new PrintedPdfDocument(context, printAttributes);

    for (int pageNum : pagesToWrite) {
        PdfDocument.Page page = document.startPage(pageNum);

        // Get the Canvas and draw content
        Canvas canvas = page.getCanvas();
        drawPageContent(canvas, pageNum);

        document.finishPage(page);
    }

    // Write to the file descriptor
    document.writeTo(new FileOutputStream(destination.getFileDescriptor()));
    document.close();

    callback.onWriteFinished(new PageRange[] { PageRange.ALL_PAGES });
}
```

### 63.6.3 Content Rect

The content rectangle accounts for margins, giving the drawable area:

```java
// frameworks/base/core/java/android/print/pdf/PrintedPdfDocument.java
Margins minMargins = attributes.getMinMargins();
final int marginLeft = (int) (((float) minMargins.getLeftMils() / MILS_PER_INCH)
        * POINTS_IN_INCH);
// ... similar for top, right, bottom
mContentRect = new Rect(marginLeft, marginTop,
        mPageWidth - marginRight, mPageHeight - marginBottom);
```

---

## 63.7 PrintManagerService -- The System Service

`PrintManagerService` wraps the `PrintManagerImpl` Binder service and integrates
with the `SystemService` lifecycle:

```java
// frameworks/base/services/print/java/com/android/server/print/PrintManagerService.java
public final class PrintManagerService extends SystemService {
    private final PrintManagerImpl mPrintManagerImpl;

    @Override
    public void onStart() {
        publishBinderService(Context.PRINT_SERVICE, mPrintManagerImpl);
    }

    @Override
    public void onUserUnlocking(@NonNull TargetUser user) {
        mPrintManagerImpl.handleUserUnlocked(user.getUserIdentifier());
    }

    @Override
    public void onUserStopping(@NonNull TargetUser user) {
        mPrintManagerImpl.handleUserStopped(user.getUserIdentifier());
    }
}
```

### 63.7.1 Multi-User Architecture

Each user gets an independent `UserState` instance that manages print services,
the spooler connection, and printer discovery:

```mermaid
graph TB
    subgraph "PrintManagerImpl"
        LOCK["Object mLock"]
        STATES["SparseArray<UserState><br/>mUserStates"]
    end

    subgraph "User 0 State"
        US0["UserState"]
        SPOOLER0["RemotePrintSpooler"]
        SERVICES0["RemotePrintService[]<br/>(active services)"]
    end

    subgraph "User 10 State"
        US10["UserState"]
        SPOOLER10["RemotePrintSpooler"]
        SERVICES10["RemotePrintService[]<br/>(active services)"]
    end

    STATES -->|"userId=0"| US0
    STATES -->|"userId=10"| US10
    US0 --> SPOOLER0
    US0 --> SERVICES0
    US10 --> SPOOLER10
    US10 --> SERVICES10
```

`UserState` is created on user unlock and destroyed on user stop:

```java
// frameworks/base/services/print/java/com/android/server/print/PrintManagerService.java
class PrintManagerImpl extends IPrintManager.Stub {
    private static final int BACKGROUND_USER_ID = -10;
    private final SparseArray<UserState> mUserStates = new SparseArray<>();
```

### 63.7.2 Permission Enforcement

The `print()` method in `PrintManagerImpl` validates:

1. The adapter is non-null
2. Printing is enabled (not disabled by device policy)
3. The calling user is the current foreground user (or a profile of it)

Printing is gated by the `UserManager.DISALLOW_PRINTING` user restriction,
which `DevicePolicyManager` sets when an admin disables printing:

```java
// frameworks/base/services/print/java/com/android/server/print/PrintManagerService.java
private boolean isPrintingEnabled() {
    return !mUserManager.hasUserRestriction(UserManager.DISALLOW_PRINTING,
            Binder.getCallingUserHandle());
}
```

When printing is disabled, `print()` fetches the human-readable reason through
`DevicePolicyManagerInternal.getPrintingDisabledReasonForUser()` and shows it in
a toast. It drives the adapter through `start()`/`finish()` so the app's
resources are released. Then it returns `null` without creating a job.

### 63.7.3 Content Observers and Broadcast Receivers

`PrintManagerImpl` registers:

- **Content observers** on `Settings.Secure.DISABLED_PRINT_SERVICES` to track
  which print services the user has *disabled* in Settings. Section 63.8.2
  explains why Android tracks the disabled set rather than the enabled set.

- **Package monitors** to detect installation, removal, or updates of print
  service packages

---

## 63.8 UserState -- Per-User Print Management

`UserState` is the core per-user coordinator. It implements three callback
interfaces:

```java
// frameworks/base/services/print/java/com/android/server/print/UserState.java
final class UserState implements
        PrintSpoolerCallbacks,       // Spooler lifecycle events
        PrintServiceCallbacks,       // Print service events
        RemotePrintServiceRecommendationServiceCallbacks {  // Recommendations
```

### 63.8.1 Internal State

```java
// Active (bound) print services
private final ArrayMap<ComponentName, RemotePrintService> mActiveServices;

// All installed print service packages
private final List<PrintServiceInfo> mInstalledServices;

// Disabled print services
private final Set<ComponentName> mDisabledServices;

// Cache of print jobs visible to apps
private final PrintJobForAppCache mPrintJobForAppCache;

// Printer discovery session mediator
private PrinterDiscoverySessionMediator mPrinterDiscoverySession;

// Spooler connection
private final RemotePrintSpooler mSpooler;
```

### 63.8.2 Service Discovery

When a user is unlocked, `UserState` discovers print services by querying
`PackageManager` for services with the action
`android.printservice.PrintService`:

```java
// frameworks/base/services/print/java/com/android/server/print/UserState.java
private final Intent mQueryIntent =
        new Intent(android.printservice.PrintService.SERVICE_INTERFACE);
```

Since Android N, the system persists the *disabled* set rather than the enabled
set. Every installed print service is considered enabled unless its
`ComponentName` appears in `Settings.Secure.DISABLED_PRINT_SERVICES` (a
colon-separated list). `readDisabledPrintServicesLocked()` parses that setting
into `mDisabledServices`, and `writeDisabledPrintServicesLocked()` persists it.
`Settings.Secure.ENABLED_PRINT_SERVICES` survives only as a one-time migration
input. `upgradePersistentStateIfNeeded()` reads any legacy enabled list and
converts it into the equivalent disabled set. Then it clears
`ENABLED_PRINT_SERVICES` to `null` so the upgrade never runs again:

```java
// frameworks/base/services/print/java/com/android/server/print/UserState.java
// Pre N we store the enabled services, in N and later we store the disabled services.
// Hence if enabledSettingValue is still set, we need to upgrade.
if (enabledSettingValue != null) {
    // ... compute disabledServices = installed - enabled ...
    writeDisabledPrintServicesLocked(disabledServices);
    Settings.Secure.putStringForUser(mContext.getContentResolver(),
            Settings.Secure.ENABLED_PRINT_SERVICES, null, mUserId);
}
```

### 63.8.3 Service Lifecycle Management

Active services are managed through `RemotePrintService` proxies:

```mermaid
flowchart TB
    UNLOCK["User Unlocked"]
    QUERY["Query PackageManager<br/>for PrintService implementations"]
    ENABLED["Filter out Settings.Secure<br/>DISABLED_PRINT_SERVICES"]
    BIND["Bind to enabled services<br/>(RemotePrintService)"]
    ACTIVE["Service active:<br/>can discover printers<br/>and process jobs"]

    STOP["User Stopped"]
    UNBIND["Unbind all services"]
    DESTROY["Destroy UserState"]

    UNLOCK --> QUERY --> ENABLED --> BIND --> ACTIVE
    STOP --> UNBIND --> DESTROY
```

When a service crashes, `RemotePrintService` receives the death notification
and schedules a restart after 500ms:

```java
// frameworks/base/services/print/java/com/android/server/print/UserState.java
private static final int SERVICE_RESTART_DELAY_MILLIS = 500;
```

---

## 63.9 PrintService -- The Plugin API

`PrintService` is the base class for print service plugins. Third-party apps
(e.g., HP Print Service, Mopria Print Service) extend this class to support
specific printers.

### 63.9.1 Service Declaration

A print service must declare itself in the manifest with specific permissions
and intent filters:

```xml
<service android:name=".MyPrintService"
         android:permission="android.permission.BIND_PRINT_SERVICE">
    <intent-filter>
        <action android:name="android.printservice.PrintService" />
    </intent-filter>
    <meta-data android:name="android.printservice"
               android:resource="@xml/printservice" />
</service>
```

The `BIND_PRINT_SERVICE` permission ensures only the system can bind to it.

### 63.9.2 Key Callbacks

```java
// frameworks/base/core/java/android/printservice/PrintService.java
public abstract class PrintService extends Service {

    // Called when the system needs to discover printers
    protected abstract PrinterDiscoverySession onCreatePrinterDiscoverySession();

    // Called when a print job is queued and ready for processing
    protected abstract void onPrintJobQueued(PrintJob printJob);

    // Called when the user requests cancellation of a print job
    protected abstract void onRequestCancelPrintJob(PrintJob printJob);

    // Called after the system binds
    protected void onConnected() { }

    // Called before the system unbinds
    protected void onDisconnected() { }
}
```

### 63.9.3 Print Job Processing Flow

```mermaid
sequenceDiagram
    participant User as User
    participant SpUI as Print UI
    participant Spooler as PrintSpooler
    participant PMS as PrintManagerService
    participant PS as PrintService

    User->>SpUI: Select printer & confirm
    SpUI->>Spooler: Spool document (PDF)
    Spooler->>PMS: Job state = QUEUED
    PMS->>PS: onPrintJobQueued(job)

    PS->>PS: job.start()
    Note over PS: State = STARTED

    PS->>PS: Read job.getDocument().getData()
    PS->>PS: Send data to printer

    alt Success
        PS->>PS: job.complete()
        Note over PS: State = COMPLETED
    else Failure
        PS->>PS: job.fail("reason")
        Note over PS: State = FAILED
    else Blocked
        PS->>PS: job.block("paper jam")
        Note over PS: State = BLOCKED
    end
```

### 63.9.4 Accessing Print Data

The print service accesses the spooled document through `PrintDocument`:

```java
// In the PrintService
@Override
protected void onPrintJobQueued(PrintJob printJob) {
    printJob.start();

    PrintDocument document = printJob.getDocument();
    InputStream data = new FileInputStream(
            document.getData().getFileDescriptor());

    // data is a PDF file -- send to printer
    sendToPrinter(data, printJob.getInfo());

    printJob.complete();
}
```

The data is always a PDF file, regardless of the original content format.

---

## 63.10 Printer Discovery

Printer discovery is managed through `PrinterDiscoverySession`, which has
its own lifecycle independent of the print service.

### 63.10.1 Discovery Lifecycle

```mermaid
stateDiagram-v2
    [*] --> Created: onCreatePrinterDiscoverySession
    Created --> Discovering: onStartPrinterDiscovery
    Discovering --> Discovering: addPrinters / removePrinters
    Discovering --> Idle: onStopPrinterDiscovery
    Idle --> Discovering: onStartPrinterDiscovery
    Idle --> Destroyed: onDestroy
    Discovering --> Destroyed: onDestroy
    Destroyed --> [*]
```

### 63.10.2 Key Methods

```java
// frameworks/base/core/java/android/printservice/PrinterDiscoverySession.java
public abstract class PrinterDiscoverySession {

    // System requests to start discovering printers
    public abstract void onStartPrinterDiscovery(List<PrinterId> priorityList);

    // System requests to stop discovering
    public abstract void onStopPrinterDiscovery();

    // System requests validation of specific printers
    public abstract void onValidatePrinters(List<PrinterId> printerIds);

    // System is interested in real-time updates for a printer
    public abstract void onStartPrinterStateTracking(PrinterId printerId);

    // System no longer needs real-time updates
    public abstract void onStopPrinterStateTracking(PrinterId printerId);

    // Session is being destroyed
    public abstract void onDestroy();

    // Services call these to report printers
    public final void addPrinters(List<PrinterInfo> printers);
    public final void removePrinters(List<PrinterId> printerIds);
}
```

### 63.10.3 PrinterInfo and Capabilities

Printers are described using `PrinterInfo`:

```java
PrinterInfo printer = new PrinterInfo.Builder(printerId, "My Printer",
        PrinterInfo.STATUS_IDLE)
    .setDescription("Color Laser Printer")
    .setCapabilities(capabilities)
    .build();
```

`PrinterCapabilitiesInfo` describes what a printer can do:

```mermaid
graph LR
    subgraph "PrinterCapabilitiesInfo"
        MS["Media Sizes<br/>(A4, Letter, etc.)"]
        RES["Resolutions<br/>(300dpi, 600dpi)"]
        CM["Color Modes<br/>(Mono, Color)"]
        DM["Duplex Modes<br/>(None, Long, Short)"]
        MG["Min Margins"]
    end
```

### 63.10.4 Priority List

The `priorityList` parameter in `onStartPrinterDiscovery()` contains printers
that should be discovered first -- typically printers the user has used
recently. This allows print services to prioritize network discovery for
known printers.

### 63.10.5 Printer State Tracking

When the user selects a printer in the print UI, the system calls
`onStartPrinterStateTracking()` for that printer. The service should then
provide real-time status updates (idle, busy, unavailable) and capabilities
if not yet provided. This lazy capability loading avoids querying all
discovered printers upfront.

---

## 63.11 The Print Spooler

The print spooler (`com.android.printspooler`) is a separate system process
that manages the print queue and hosts the print preview UI.

### 63.11.1 RemotePrintSpooler

`RemotePrintSpooler` is the system service's proxy to the spooler process:

```java
// frameworks/base/services/print/java/com/android/server/print/RemotePrintSpooler.java
final class RemotePrintSpooler {
    private static final long BIND_SPOOLER_SERVICE_TIMEOUT =
            (Build.IS_ENG) ? 120000 : 10000;

    private final ServiceConnection mServiceConnection = new MyServiceConnection();
    private IPrintSpooler mRemoteInstance;
```

### 63.11.2 Timed Remote Calls

Spooler calls that need a return value go through `TimedRemoteCaller`
instances to enforce timeouts. These calls get or set print job info, state,
and tags, and they include the custom printer icon operations:

```java
// Individual timed callers for each operation
private final GetPrintJobInfosCaller mGetPrintJobInfosCaller;
private final GetPrintJobInfoCaller mGetPrintJobInfoCaller;
private final SetPrintJobStateCaller mSetPrintJobStatusCaller;
private final SetPrintJobTagCaller mSetPrintJobTagCaller;
```

Fire-and-forget operations such as `createPrintJob()`, `writePrintJobData()`,
and `setStatus()` skip the timed callers and invoke the remote `IPrintSpooler`
instance directly.

The binding timeout is 10 seconds on production builds, 120 seconds on
engineering builds (to accommodate debugger attachment).

### 63.11.3 Spooler Binding Lifecycle

```mermaid
sequenceDiagram
    participant US as UserState
    participant RPS as RemotePrintSpooler
    participant SP as PrintSpooler (separate process)

    US->>RPS: getPrintJobInfos()
    RPS->>RPS: ensureBound()

    alt Not bound
        RPS->>SP: bindService(Intent)
        Note over RPS: Wait up to 10s
        SP-->>RPS: onServiceConnected()
    end

    RPS->>SP: IPrintSpooler.getPrintJobInfos()
    SP-->>RPS: results
    RPS-->>US: results

    Note over RPS: Spooler reports all print jobs handled
    RPS->>SP: unbindService()
```

### 63.11.4 Spooler Callbacks

The spooler notifies the system service of state changes through
`PrintSpoolerCallbacks`:

```java
// frameworks/base/services/print/java/com/android/server/print/RemotePrintSpooler.java
public static interface PrintSpoolerCallbacks {
    public void onPrintJobQueued(PrintJobInfo printJob);
    public void onAllPrintJobsForServiceHandled(ComponentName printService);
    public void onPrintJobStateChanged(PrintJobInfo printJob);
}
```

---

## 63.12 RemotePrintService -- Service Process Proxy

`RemotePrintService` manages the lifecycle of a bound print service:

```java
// frameworks/base/services/print/java/com/android/server/print/RemotePrintService.java
final class RemotePrintService implements DeathRecipient {
    private final List<Runnable> mPendingCommands = new ArrayList<>();
    private IPrintService mPrintService;
    private boolean mBinding;
    private boolean mHasActivePrintJobs;
    private boolean mHasPrinterDiscoverySession;
```

### 63.12.1 Deferred Commands

If the service is not yet bound when a command arrives, it is added to
`mPendingCommands` and executed after binding completes:

```mermaid
flowchart TB
    CMD["Command arrives"]
    BOUND{"Service<br/>bound?"}
    EXEC["Execute immediately"]
    QUEUE["Add to mPendingCommands"]
    BIND["Initiate binding"]
    CONNECTED["onServiceConnected()"]
    FLUSH["Execute all pending commands"]

    CMD --> BOUND
    BOUND -->|"Yes"| EXEC
    BOUND -->|"No"| QUEUE
    QUEUE --> BIND
    BIND --> CONNECTED
    CONNECTED --> FLUSH
```

### 63.12.2 Death Handling

When a print service process dies:

```java
// frameworks/base/services/print/java/com/android/server/print/RemotePrintService.java
// implements DeathRecipient
```

The `RemotePrintService` detects the death, notifies `UserState` through
`PrintServiceCallbacks.onServiceDied()`, and the `UserState` schedules
a restart after 500ms.

### 63.12.3 Tracked Printers

The proxy tracks which printers are being actively monitored:

```java
@GuardedBy("mLock")
private List<PrinterId> mTrackedPrinterList;
```

This allows the proxy to re-request printer state tracking after a service
restart, providing seamless recovery from service crashes.

---

## 63.13 The Complete Print Flow

Here is the end-to-end flow from a user pressing "Print" in an application
to the document arriving at the printer:

```mermaid
sequenceDiagram
    participant User
    participant App as Application
    participant PM as PrintManager
    participant PMS as PrintManagerService
    participant US as UserState
    participant SP as PrintSpooler
    participant PUI as Print UI
    participant PDA as PrintDocumentAdapter
    participant RPS as RemotePrintService
    participant PS as PrintService
    participant Printer

    User->>App: Press "Print"
    App->>PM: print("doc", adapter, attrs)
    PM->>PMS: Binder: print()
    PMS->>US: print()
    US-->>PMS: IntentSender (EXTRA_PRINT_DIALOG_INTENT)
    PMS-->>PM: Bundle result
    PM->>PUI: startIntentSender (launch print dialog)

    PUI->>PUI: Show printer selection

    Note over PUI,PS: Printer Discovery
    US->>RPS: createPrinterDiscoverySession()
    RPS->>PS: onCreatePrinterDiscoverySession()
    PS->>PS: Discover printers (mDNS, etc.)
    PS-->>RPS: addPrinters([...])
    RPS-->>PUI: Show discovered printers

    User->>PUI: Select printer & options

    Note over PUI,PDA: Document Rendering
    PUI->>PDA: onLayout(attributes)
    PDA-->>PUI: onLayoutFinished(info)
    PUI->>PDA: onWrite(pages, fd)
    PDA->>PDA: Render pages as PDF
    PDA-->>PUI: onWriteFinished(pages)

    User->>PUI: Press "Print" button

    Note over SP,Printer: Print Execution
    PUI->>SP: createPrintJob()
    SP->>SP: Spool PDF document
    SP->>PMS: Job state = QUEUED
    PMS->>US: onPrintJobQueued()
    US->>RPS: onPrintJobQueued(job)
    RPS->>PS: onPrintJobQueued(job)

    PS->>PS: job.start()
    PS->>PS: Read PDF from job.getDocument()
    PS->>Printer: Send print data
    Printer-->>PS: Print complete
    PS->>PS: job.complete()
```

---

## 63.14 The print() Method Internals

The `UserState.print()` method reveals the internal mechanics of job creation:

```java
// frameworks/base/services/print/java/com/android/server/print/UserState.java
public Bundle print(@NonNull String printJobName, @NonNull IPrintDocumentAdapter adapter,
        @Nullable PrintAttributes attributes, @NonNull String packageName, int appId) {
    // Create print job place holder.
    final PrintJobInfo printJob = new PrintJobInfo();
    printJob.setId(new PrintJobId());
    printJob.setAppId(appId);
    printJob.setLabel(printJobName);
    printJob.setAttributes(attributes);
    printJob.setState(PrintJobInfo.STATE_CREATED);
    printJob.setCopies(1);
    printJob.setCreationTime(System.currentTimeMillis());

    // Track this job so we can forget it when the creator dies.
    if (!mPrintJobForAppCache.onPrintJobCreated(adapter.asBinder(), appId, printJob)) {
        return null; // Client is dead
    }

    Intent intent = new Intent(PrintManager.ACTION_PRINT_DIALOG);
    intent.setData(Uri.fromParts("printjob", printJob.getId().flattenToString(), null));
    intent.putExtra(PrintManager.EXTRA_PRINT_DOCUMENT_ADAPTER, adapter.asBinder());
    intent.putExtra(PrintManager.EXTRA_PRINT_JOB, printJob);
    intent.putExtra(Intent.EXTRA_PACKAGE_NAME, packageName);

    ActivityOptions activityOptions = ActivityOptions.makeBasic()
            .setPendingIntentCreatorBackgroundActivityStartMode(
                    ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_DENIED);
    IntentSender intentSender = PendingIntent.getActivityAsUser(
            mContext, 0, intent, PendingIntent.FLAG_ONE_SHOT
                    | PendingIntent.FLAG_CANCEL_CURRENT | PendingIntent.FLAG_IMMUTABLE,
            activityOptions.toBundle(), new UserHandle(mUserId)).getIntentSender();

    Bundle result = new Bundle();
    result.putParcelable(PrintManager.EXTRA_PRINT_JOB, printJob);
    result.putParcelable(PrintManager.EXTRA_PRINT_DIALOG_INTENT, intentSender);
    return result;
}
```

Key implementation details:

1. **Death tracking**: The adapter Binder is monitored via `PrintJobForAppCache` --
   if the creating app dies, its print jobs are cleaned up

2. **PendingIntent**: The print dialog is launched through a `PendingIntent`
   wrapped in a Bundle under `EXTRA_PRINT_DIALOG_INTENT`. The client
   (`PrintManager.print()` in Section 63.2.1) reads that `IntentSender` and starts
   it. This way the dialog runs with the correct security context across process
   boundaries

3. **Background activity restriction**: The `PendingIntent` is built with
   `setPendingIntentCreatorBackgroundActivityStartMode(MODE_BACKGROUND_ACTIVITY_START_DENIED)`,
   so the *creating* app cannot use this intent to launch background activities

4. **Initial state**: Every print job starts as `STATE_CREATED` with 1 copy

### 63.14.1 PrintJobForAppCache

When applications create print jobs, they are tracked in a cache keyed by
app ID. This serves two purposes:

- **Job fusion**: The cache merges with spooler data in `getPrintJobInfos()`
  to provide a complete view. The spooler does not store terminal-state jobs,
  while the cache retains them until the app dies

- **Tag stripping**: Tags and advanced options are stripped when returning
  jobs to apps -- these are only visible to print services

```java
// frameworks/base/services/print/java/com/android/server/print/UserState.java
public List<PrintJobInfo> getPrintJobInfos(int appId) {
    List<PrintJobInfo> cachedPrintJobs = mPrintJobForAppCache.getPrintJobs(appId);
    // Note that the print spooler is not storing print jobs that
    // are in a terminal state as it is non-trivial to properly update
    // the spooler state for when to forget print jobs in terminal state.
    // Therefore, we fuse the cached print jobs for running apps (some
    // jobs are in a terminal state) with the ones that the print
    // spooler knows about (some jobs are being processed).
```

### 63.14.2 Cancel and Restart Flow

Canceling a print job involves both the spooler and the print service:

```mermaid
sequenceDiagram
    participant App
    participant US as UserState
    participant SP as RemotePrintSpooler
    participant PS as RemotePrintService

    App->>US: cancelPrintJob(jobId)
    US->>SP: setPrintJobCancelling(jobId, true)

    alt Job is not FAILED
        US->>PS: onRequestCancelPrintJob(jobInfo)
        Note over PS: Best-effort cancel
        PS->>SP: setPrintJobState(CANCELED)
    else Job is FAILED
        US->>SP: setPrintJobState(CANCELED)
        Note over US: No service cooperation needed
    end
```

Restarting a failed job simply transitions it back to `QUEUED`:

```java
// frameworks/base/services/print/java/com/android/server/print/UserState.java
public void restartPrintJob(@NonNull PrintJobId printJobId, int appId) {
    PrintJobInfo printJobInfo = getPrintJobInfo(printJobId, appId);
    if (printJobInfo == null || printJobInfo.getState() != PrintJobInfo.STATE_FAILED) {
        return;
    }
    mSpooler.setPrintJobState(printJobId, PrintJobInfo.STATE_QUEUED, null);
}
```

### 63.14.3 Job Routing to Services

When the spooler notifies that a job is queued, `UserState` routes it to the
correct print service based on the printer's `ComponentName`:

```java
// frameworks/base/services/print/java/com/android/server/print/UserState.java
@Override
public void onPrintJobQueued(PrintJobInfo printJob) {
    ComponentName printServiceName = printJob.getPrinterId().getServiceName();
    RemotePrintService service = mActiveServices.get(printServiceName);

    if (service != null) {
        service.onPrintJobQueued(printJob);
    } else {
        // The service is no longer enabled
        mSpooler.setPrintJobState(printJob.getId(), PrintJobInfo.STATE_FAILED,
                mContext.getString(R.string.reason_service_unavailable));
    }
}
```

The targeted print service can be disabled after the user selects the printer
and before the job is queued. In that case the job immediately fails with
"service unavailable."

---

## 63.15 PrintManagerImpl Binder Service

The `PrintManagerImpl` inner class handles all Binder calls with careful
security enforcement:

### 63.15.1 User Resolution

Every API call resolves the calling user and validates permissions:

```java
// frameworks/base/services/print/java/com/android/server/print/PrintManagerService.java
final int resolvedUserId = resolveCallingUserEnforcingPermissions(userId);
final int resolvedAppId;
final UserState userState;
synchronized (mLock) {
    // Only the current group members can start new print jobs.
    if (resolveCallingProfileParentLocked(resolvedUserId) != getCurrentUserId()) {
        return null;
    }
    resolvedAppId = resolveCallingAppEnforcingPermissions(appId);
    resolvedPackageName = resolveCallingPackageNameEnforcingSecurity(packageName);
    userState = getOrCreateUserStateLocked(resolvedUserId, false);
}
```

### 63.15.2 Custom Printer Icon Security

Custom printer icons from print services undergo user boundary validation
to prevent cross-user information leakage:

```java
// frameworks/base/services/print/java/com/android/server/print/PrintManagerService.java
private Icon validateIconUserBoundary(Icon icon, int resolvedCallingId) {
    if (icon != null && (icon.getType() == Icon.TYPE_URI
            || icon.getType() == Icon.TYPE_URI_ADAPTIVE_BITMAP)) {
        final int iconUserId = ContentProvider.getUserIdFromAuthority(
                icon.getUri().getAuthority(), resolvedCallingId);
        synchronized (mLock) {
            if (resolveCallingProfileParentLocked(iconUserId) != getCurrentUserId()) {
                return null; // Block cross-user icon access
            }
        }
    }
    return icon;
}
```

### 63.15.3 Print Services Query

The `READ_PRINT_SERVICES` permission is required to enumerate print services:

```java
// frameworks/base/services/print/java/com/android/server/print/PrintManagerService.java
public List<PrintServiceInfo> getPrintServices(int selectionFlags, int userId) {
    Preconditions.checkFlagsArgument(selectionFlags,
            PrintManager.DISABLED_SERVICES | PrintManager.ENABLED_SERVICES);
    mContext.enforceCallingOrSelfPermission(
            android.Manifest.permission.READ_PRINT_SERVICES, null);
```

---

## 63.16 Print Service Recommendations

Android provides a recommendation system for suggesting print services that
the user might want to install. `RemotePrintServiceRecommendationService`
handles the connection to recommendation services:

```java
// frameworks/base/services/print/java/com/android/server/print/
// RemotePrintServiceRecommendationService.java
```

Recommendations are displayed in the print UI when no installed print service
can communicate with a discovered printer.

The default recommendation host lives in
`frameworks/base/packages/PrintRecommendationService/`.
`RemotePrintServiceRecommendationService` binds `RecommendationServiceImpl`
(`src/com/android/printservice/recommendation/RecommendationServiceImpl.java:43-165`)
via the `android.printservice.recommendation.RecommendationService` action and
`BIND_PRINT_RECOMMENDATION_SERVICE` (`AndroidManifest.xml:33-41`). On
`onConnected()`, `RecommendationServiceImpl` acquires a `WifiManager.MulticastLock`
and starts `RemotePrintServicePlugin` wrappers (`RemotePrintServicePlugin.java:33-119`).
These wrappers run XML-driven `MDNSFilterPlugin` rules
(`res/xml/vendorconfigs.xml:19-69`) alongside vendor plugins for HP, Mopria,
Samsung, and Xerox.

Each plugin runs `MDNSFilteredDiscovery`
(`util/MDNSFilteredDiscovery.java:38-120`) over `NsdManager` (`Context.NSD_SERVICE`)
and `NsdResolveQueue` (`util/NsdResolveQueue.java:31-89`) to match `_ipp._tcp` and
vendor mDNS advertisements. When discovered printers change,
`RecommendationServiceImpl.onChanged()` (`RecommendationServiceImpl.java:144-164`)
pushes `RecommendationInfo` lists through `IRecommendationServiceCallbacks` to
`UserState.onPrintServiceRecommendationsUpdated()`
(`frameworks/base/services/print/java/com/android/server/print/UserState.java:824-828`).
`PrintSpooler`'s `AddPrinterActivity` loads these via
`PrintServiceRecommendationsLoader`
(`frameworks/base/packages/PrintSpooler/src/com/android/printspooler/ui/AddPrinterActivity.java:240-262,761-830`),
filtering out already-installed packages. It surfaces vendor plugins alongside
Print Settings' service management
(`packages/apps/Settings/src/com/android/settings/print/PrintSettingsFragment.java:284-317`).

---

## 63.17 AIDL Interfaces

The print framework defines several AIDL interfaces for cross-process
communication:

| Interface | Direction | Purpose |
|-----------|-----------|---------|
| `IPrintManager` | App -> System | Print job creation, query, cancel |
| `IPrintDocumentAdapter` | System -> App | Layout and write callbacks |
| `IPrintDocumentAdapterObserver` | App -> System | Adapter destruction notification (the app's adapter delegate tells the spooler its activity was destroyed) |
| `IPrintSpooler` | System -> Spooler | Job management in spooler |
| `IPrintSpoolerCallbacks` | Spooler -> System | Job state change callbacks |
| `IPrintSpoolerClient` | Spooler -> System | Job-queued / all-jobs-handled callbacks (registered by the system via `IPrintSpooler.setClient()`) |
| `IPrintService` | System -> Service | Print service control |
| `IPrintServiceClient` | Service -> System | Printer and job updates |
| `IPrintJobStateChangeListener` | System -> App | Job state notifications |
| `IPrintServicesChangeListener` | System -> App | Service list notifications |
| `IPrinterDiscoveryObserver` | System -> App | Printer discovery events |
| `ILayoutResultCallback` | App -> System | Layout result delivery |
| `IWriteResultCallback` | App -> System | Write result delivery |

### 63.17.1 Listener Interfaces

The `PrintManager` client API exposes three listener interfaces:

```java
// frameworks/base/core/java/android/print/PrintManager.java

// Notified when any print job state changes
public interface PrintJobStateChangeListener {
    void onPrintJobStateChanged(PrintJobId printJobId);
}

// Notified when the set of print services changes
@SystemApi
public interface PrintServicesChangeListener {
    void onPrintServicesChanged();
}

// Notified when print service recommendations change
@SystemApi
public interface PrintServiceRecommendationsChangeListener {
    void onPrintServiceRecommendationsChanged();
}
```

State change listeners are wrapped in Binder-compatible wrappers and delivered
through the main looper handler:

```java
// frameworks/base/core/java/android/print/PrintManager.java
mHandler = new Handler(context.getMainLooper(), null, false) {
    @Override
    public void handleMessage(Message message) {
        switch (message.what) {
            case MSG_NOTIFY_PRINT_JOB_STATE_CHANGED: {
                SomeArgs args = (SomeArgs) message.obj;
                PrintJobStateChangeListenerWrapper wrapper =
                        (PrintJobStateChangeListenerWrapper) args.arg1;
                PrintJobStateChangeListener listener = wrapper.getListener();
                if (listener != null) {
                    PrintJobId printJobId = (PrintJobId) args.arg2;
                    listener.onPrintJobStateChanged(printJobId);
                }
                args.recycle();
            } break;
        }
    }
};
```

### 63.17.2 PrintManager Internal Extras

The `PrintManager` uses several hidden extras for communication with the
print dialog activity:

```java
// frameworks/base/core/java/android/print/PrintManager.java
public static final String ACTION_PRINT_DIALOG = "android.print.PRINT_DIALOG";
public static final String EXTRA_PRINT_DIALOG_INTENT =
        "android.print.intent.extra.EXTRA_PRINT_DIALOG_INTENT";
public static final String EXTRA_PRINT_JOB =
        "android.print.intent.extra.EXTRA_PRINT_JOB";
public static final String EXTRA_PRINT_DOCUMENT_ADAPTER =
        "android.print.intent.extra.EXTRA_PRINT_DOCUMENT_ADAPTER";
public static final int APP_ID_ANY = -2;
```

The `APP_ID_ANY` constant is used by `getGlobalPrintManagerForUser()` to create
a `PrintManager` instance that can access all print jobs regardless of app ID.

---

## 63.18 PrintFileDocumentAdapter

For the common case of printing an existing file, Android provides
`PrintFileDocumentAdapter`:

```java
// frameworks/base/core/java/android/print/PrintFileDocumentAdapter.java
```

This adapter handles reading from a `File` and writing to the print
spooler without the application needing to implement the full
`PrintDocumentAdapter` contract.

---

## 63.19 Threading Model

The print framework uses careful threading to avoid blocking the UI:

| Component | Thread | Purpose |
|-----------|--------|---------|
| `PrintManager` callbacks | Main thread | Deliver state changes to app |
| `PrintDocumentAdapter.onLayout()` | Main thread | App-driven layout |
| `PrintDocumentAdapter.onWrite()` | Main thread | App-driven rendering |
| `PrintManagerImpl` operations | Binder thread | Service request handling |
| `RemotePrintSpooler` calls | Background thread | Spooler IPC (may block) |
| `RemotePrintService` operations | system_server main thread (`Handler.getMain()`) | Service binding and command dispatch |
| `UserState` state management | Synchronized on `mLock` | Thread-safe state access |

The documentation explicitly warns:

> The calls [to RemotePrintSpooler] might be blocking and need the main
> thread to be unblocked to finish. Hence do not call this while holding
> any monitors that might need to be acquired on the main thread.

---

## 63.20 Security Model

The print framework enforces several security boundaries:

### 63.20.1 Permission Requirements

| Permission | Purpose |
|-----------|---------|
| `BIND_PRINT_SERVICE` | Only system can bind to print services |
| `INTERACT_ACROSS_USERS_FULL` | Cross-user print management |
| Feature: `FEATURE_PRINTING` | Device must support printing |

### 63.20.2 App Isolation

Applications can only see their own print jobs. The `PrintJobForAppCache`
in `UserState` maintains per-app caches:

```java
// frameworks/base/services/print/java/com/android/server/print/UserState.java
private final PrintJobForAppCache mPrintJobForAppCache = new PrintJobForAppCache();
```

### 63.20.3 Device Policy Integration

Enterprise management disables printing by setting the
`UserManager.DISALLOW_PRINTING` user restriction. `isPrintingEnabled()` checks
that restriction for the calling user. When it is set, `print()` and
`restartPrintJob()` refuse to proceed. Also, `print()` surfaces the admin's
reason string via `DevicePolicyManagerInternal`:

```java
// frameworks/base/services/print/java/com/android/server/print/PrintManagerService.java
if (!isPrintingEnabled()) {
    DevicePolicyManagerInternal dpmi =
            LocalServices.getService(DevicePolicyManagerInternal.class);
    CharSequence disabledMessage = dpmi.getPrintingDisabledReasonForUser(callingUserId);
    if (disabledMessage != null) {
        Toast.makeText(mContext, Looper.getMainLooper(), disabledMessage,
                Toast.LENGTH_LONG).show();
    }
    // Drive the adapter through start()/finish() and return null.
}
```

---

## 63.21 Debugging Print Services

### 63.21.1 Shell Commands

The `PrintShellCommand` class implements two `cmd print` subcommands, both of
which control whether the system may bind to print services published by instant
apps:

```bash
# Read the instant-app binding policy for a user (default: USER_SYSTEM)
$ adb shell cmd print get-bind-instant-service-allowed [--user <USER_ID>]

# Set the instant-app binding policy
$ adb shell cmd print set-bind-instant-service-allowed [--user <USER_ID>] true|false
```

The richest view of live print state comes from `dumpsys`, which prints every
`UserState`'s installed services, active services, spooler binding, and cached
print jobs:

```bash
# Dump print manager state (text)
$ adb shell dumpsys print

# Dump as protobuf for structured analysis
$ adb shell dumpsys print --proto
```

The `dumpsys print` handler in `PrintManagerService` (Section 63.7) snapshots
the per-user `UserState` list under `mLock`. Then it renders the list through a
`DualDumpOutputStream`. That stream targets either an `IndentingPrintWriter`
(text) or a `ProtoOutputStream` (`--proto`).

### 63.21.2 Logging

The print framework classes do not consult `Log.isLoggable()`, so the usual
`adb shell setprop log.tag.<TAG> VERBOSE` recipe has no effect on them. Their
verbose output is gated on compile-time constants instead. `PrintManager`,
`RemotePrintSpooler`, `RemotePrintService`, and `UserState` each declare a
`DEBUG` flag that ships as `false`. `PrintManagerService` has no debug gate
at all:

```java
// frameworks/base/core/java/android/print/PrintManager.java
private static final boolean DEBUG = false;
```

The extra logging therefore requires a rebuild of the framework with
`DEBUG = true` in the classes of interest. On a production build, the practical
alternatives are `dumpsys print` (Section 63.21.1) and a logcat filter. The
filter shows the messages that the framework emits unconditionally (errors and
warnings).

### 63.21.3 Proto Dump

The print framework supports protobuf-based dumps for structured analysis:

```java
// frameworks/base/services/print/java/com/android/server/print/UserState.java
// Uses PrintUserStateProto, CachedPrintJobProto, InstalledPrintServiceProto,
// PrinterDiscoverySessionProto for structured dumps
```

---

## 63.22 Key Constants Reference

| Constant | Value | Location |
|----------|-------|----------|
| `PRINT_SPOOLER_PACKAGE_NAME` | `com.android.printspooler` | `PrintManager.java` |
| `BIND_SPOOLER_SERVICE_TIMEOUT` | 10,000ms (eng: 120,000ms) | `RemotePrintSpooler.java` |
| `SERVICE_RESTART_DELAY_MILLIS` | 500ms | `UserState.java` |
| `MILS_PER_INCH` | 1000 | `PrintedPdfDocument.java` |
| `POINTS_IN_INCH` | 72 | `PrintedPdfDocument.java` |
| `COMPONENT_NAME_SEPARATOR` | `:` | `UserState.java` |
| `BACKGROUND_USER_ID` | -10 | `PrintManagerImpl` |
| Service action | `android.printservice.PrintService` | `PrintService.java` |
| Meta-data key | `android.printservice` | `PrintService.java` |

---

## 63.23 Printer Setup Activity (Android 17)

Android 17 lets a print service publish a *setup* activity for a printer, in
addition to the long-standing *info* activity. The motivating case is a printer
that a service can discover but cannot print to until the user finishes a
one-time setup step. Examples of such a step are claiming the printer, entering
credentials, and installing a vendor profile.

Android 17 initially guarded this feature behind the
`android.print.flags.enable_setup_activity` aconfig flag. In Android 17 QPR2, the
`@FlaggedApi` annotation and all runtime flag checks were removed from
`PrinterInfo` and `PrintActivity`. The setup activity contract is now always
enabled, while `enable_setup_activity` remains declared in
`frameworks/base/core/java/android/print/flags/flags.aconfig`.

### 63.23.1 The setup intent on PrinterInfo

`PrinterInfo` carries a nullable `mSetupIntent` (`PendingIntent`) alongside the
existing `mInfoIntent`. A print service attaches it from
`PrinterInfo.Builder.setSetupIntent()`:

```java
// frameworks/base/core/java/android/print/PrinterInfo.java
public @NonNull Builder setSetupIntent(@NonNull PendingIntent setupIntent) {
    mSetupIntent = Objects.requireNonNull(setupIntent);
    return this;
}
```

The constructor, parceling, `hashCode()`, `equals()`, and `toString()` read and
write `mSetupIntent` unconditionally in Android 17 QPR2. The accessor
`getSetupIntent()` is deliberately marked `@hide`. Only the framework's own
print UI is meant to launch the setup screen. A third-party app that gets a
`PrinterInfo` through other APIs cannot start it.

### 63.23.2 How the spooler blocks printing until setup completes

The print dialog (`PrintActivity` in the spooler) treats a printer with a setup
intent as not-yet-printable. `needsSetup()` returns true whenever the selected
printer carries a non-null setup intent:

```java
// frameworks/base/packages/PrintSpooler/src/com/android/printspooler/ui/PrintActivity.java
private static boolean needsSetup(PrinterInfo printer) {
    return printer != null && printer.getSetupIntent() != null;
}
```

When the user tries to print, `setupAndPrint()` first checks `needsSetup()`. If
setup is required, it launches the service's setup `PendingIntent` for a result
(rather than confirming the print job). This lets the activity launch from the spooler
via `MODE_BACKGROUND_ACTIVITY_START_ALLOWED`. Only when setup is not
required (or has completed) does the spooler fall through to `confirmPrint()`:

```mermaid
flowchart TB
    PRESS["User presses Print"]
    NEEDS{"needsSetup printer<br/>(setupIntent != null)?"}
    LAUNCH["startIntentSenderForResult<br/>(printer setup activity)"]
    DONE{"Setup result OK?"}
    UPDATE["onSetupActivityResult:<br/>adopt returned printer,<br/>return to dialog"]
    CONFIRM["confirmPrint<br/>(spool job, STATE_QUEUED)"]
    STAY["Stay on print dialog"]

    PRESS --> NEEDS
    NEEDS -->|"No"| CONFIRM
    NEEDS -->|"Yes"| LAUNCH
    LAUNCH --> DONE
    DONE -->|"Yes"| UPDATE
    DONE -->|"No"| STAY
```

A successful setup result does not spool the job directly. `onSetupActivityResult()`
only adopts the printer that the setup activity returns. This may be an
alternate printer, in case the user picks a different one during setup. The
method then updates the print attributes from the capabilities of that printer
and returns to the dialog. The user then presses Print again, and with the
printer no longer needing setup, the spooler falls through to `confirmPrint()`.
In Android 17 QPR2, `com.android.printspooler.flags.setup_ui_fixes` (enabled in
`cp3a` and `cp4a`) hardens `PrintActivity` setup-intent tracking, print button
enablement, and destination-prompt handling.

---

## 63.24 Print Telemetry (Android 17)

Android 17 adds structured statsd metrics to the print spooler so the platform
can measure print outcomes, discovery, and UI engagement. Android 17 initially
gated this logging behind `com.android.printspooler.flags.printing_telemetry`
and `com.android.bips.flags.printing_telemetry`. In Android 17 QPR2, both flags
were removed, so all `Framework*` and `Bips*` statsd atoms are logged
unconditionally.

### 63.24.1 The statsd atoms

The atoms live in a dedicated extension file and are emitted by the
`printspooler` and `builtinprintservice` modules:

```text
# frameworks/proto_logging/stats/atoms/printing/printing_extension_atoms.proto
FrameworkPrintJob              (1071) - final job state + attributes
FrameworkPrinterDiscovery      (1072) - discovered printer + capabilities
FrameworkMainPrintUiLaunched   (1073) - print dialog opened
FrameworkAdvancedOptionsUiLaunched (1074) - advanced options opened
```

`FrameworkPrintJob` carries these fields:

- the terminal state (completed / failed / canceled / abandoned)
- color mode, media size, and horizontal/vertical DPI
- orientation, duplex mode, and document type
- whether the output was saved to PDF
- the page count and the print service UID

`FrameworkPrinterDiscovery` records the discovering service UID and
the printer's supported color modes, media sizes, and duplex modes. Four
more `Bips*` atoms (1075-1078) come from the built-in print service
(`builtinprintservice`) rather than the spooler.

### 63.24.2 Where the events are logged

`PrintSpoolerService.logPrintJobFinalState()` emits a `FrameworkPrintJob` when a
job reaches a final spooler state. In Android 17 QPR2, it also accepts an
`isAbandoned` flag so dismissing the print preview (`STATE_CREATED` to
`STATE_CANCELED`) logs `ABANDONED` (`StatsAsyncLogger.kt:276, 844-847`):

```java
// frameworks/base/packages/PrintSpooler/src/com/android/printspooler/model/PrintSpoolerService.java
private void logPrintJobFinalState(PrinterId printerId, PrintJobInfo printJob,
        boolean isAbandoned) {
    // ... resolve serviceUId, read PrintAttributes + PrintDocumentInfo ...
    StatsAsyncLogger.INSTANCE.PrintJob(serviceUId, state, colorMode, size,
            resolution, duplexMode, docType, savedPdf, pageCount, isAbandoned);
}
```

The proto comments name the exact source files for each atom. `FrameworkPrintJob`
is logged from `PrintSpoolerService.java`. `FrameworkPrinterDiscovery` is logged
from `PrinterDiscoverySession.java`. The two UI-launch atoms are logged from
`PrintActivity.java`.

In Android 17 QPR2, `com.android.printspooler.flags.enable_additional_printing_telemetry`
(enabled in `cp3a` and `cp4a`) populates `calling_package_uid` on
`FrameworkMainPrintUiLaunched` (`PrintActivity.java:2348-2359`). Small accessors
on `PrintAttributes` and `PrintDocumentInfo` supply the media-size and
document-type fields read by the logger.

---

## 63.25 The Spooler Is No Longer Preinstalled Everywhere (Android 17)

Earlier releases assumed `com.android.printspooler` was present on every user.
Android 17 turns the preinstall into an explicit `install-in-user-type`
allowlist. The spooler ships only for the listed user types (full users plus the
clone, managed, and private profiles). It does not ship unconditionally for
every user.

```xml
<!-- build/make/target/product/sysconfig/preinstalled-packages-platform-handheld-system.xml -->
<install-in-user-type package="com.android.printspooler">
    <install-in user-type="FULL" />
    <install-in user-type="android.os.usertype.profile.CLONE" />
    <install-in user-type="android.os.usertype.profile.MANAGED" />
    <install-in user-type="android.os.usertype.profile.PRIVATE" />
</install-in-user-type>
```

Because the spooler can now be absent on a given user, code that talks to it
must tolerate that. The `dumpsys print` path is the visible example. A stale
implementation called into `RemotePrintSpooler.dump()` for every user state.
That call failed when the spooler package was not installed. Android 17 adds an
install check that short-circuits the dump:

```java
// frameworks/base/services/print/java/com/android/server/print/RemotePrintSpooler.java
public void dump(@NonNull DualDumpOutputStream dumpStream) {
    synchronized (mLock) {
        if (!isInstalled()) {
            return;
        }
        // ... write is_destroyed / is_bound ...
    }
}

private boolean isInstalled() {
    try {
        mContext.createPackageContextAsUser(PRINT_SPOOLER_PACKAGE_NAME, 0, mUserHandle);
        return true;
    } catch (PackageManager.NameNotFoundException e) {
        return false;
    } catch (Exception e) {
        Slog.e(LOG_TAG, "Failed to check if print spooler is installed", e);
        return false;
    }
}
```

`isInstalled()` probes for the spooler package on the proxy's own
`mUserHandle` via `createPackageContextAsUser()`. When it returns false the dump
is skipped for that user, so `adb shell dumpsys print` succeeds on devices where
some users have no spooler.

---

## 63.26 Print Spooler Lifecycle, UI, and Notification Updates (Android 17 QPR2)

Android 17 QPR2 adds spooler memory-saving hooks, Live Update notifications,
PDF landscape scaling fixes, and initial Compose preview scaffolding. Several
of these paths are still staged behind release flags.

### 63.26.1 Idle Spooler Auto-Unbind and Boot-Cleanup Skip

Two `android.print.flags` bugfix flags reduce unnecessary `PrintSpooler`
process bindings (`frameworks/base/core/java/android/print/flags/flags.aconfig:12-30`).
Both flags are enabled in `trunk_staging`, but neither is enabled in `cp4a`:

- **Boot cleanup skip (`skip_unneeded_print_cleanup`)**: `PrintUserStateStore`
  (`frameworks/base/services/print/java/com/android/server/print/PrintUserStateStore.java:42-161`)
  persists a boolean flag in `print/print_user_state.xml` under the user's
  `system_ce` directory. When `hasPrintJobsToPrune()` is false,
  `UserState.removeObsoletePrintJobs()` and
  `failScheduledPrintJobsForServiceInternal()` return early without binding the
  spooler (`UserState.java:256-258, 1212-1214`). `UserState` tracks active jobs
  in `mActivePrintJobs`, treating `STATE_COMPLETED` and `STATE_CANCELED` as
  terminal while retaining `STATE_FAILED` for user restarts (`UserState.java:285-300`).
- **Idle auto-unbind (`enable_print_spooler_auto_unbind`)**: After each IPC
  operation completes, `RemotePrintSpooler.onOperationEndLocked()` checks
  `mActiveOperationCount == 0` and schedules `mUnbindRunnable` after
  `UNBIND_SPOOLER_DELAY_TIMEOUT` (15,000 ms, `RemotePrintSpooler.java:87, 221-232`).
  If no operations or active print jobs remain (`!mHasActivePrintJobs`), the
  proxy calls `unbindLocked()` so the spooler process can exit (`RemotePrintSpooler.java:107-127`).

### 63.26.2 Live Update Notifications and Job Failure Importance

`NotificationController` (`frameworks/base/packages/PrintSpooler/src/com/android/printspooler/model/NotificationController.java`)
modernizes print notifications in Android 17 QPR2:

- **Live Update progress (`com.android.printspooler.flags.enable_live_update_notifications`)**:
  Enabled in `cp4a`, this flag switches active print notifications from
  legacy progress bars to `Notification.ProgressStyle`
  (`NotificationController.java:324-330`). It also shows custom printer large
  icons and posts dismissible notifications when jobs complete
  (`NotificationController.java:132-160`). For canceled jobs,
  `PrintSpoolerService` notifies only when `oldState` is not `STATE_CREATED` or
  `STATE_FAILED`, after queuing or starting (`PrintSpoolerService.java:629-639`,
  `NotificationController.java:167-195`).
- **Failure importance (`com.android.printspooler.flags.raise_notification_importance`)**:
  Enabled in `cp3a` and `cp4a`, this flag elevates failure notifications and
  removes `setOngoing(true)` on failed jobs so users can dismiss them
  (`NotificationController.java:94, 313-315, 525-541`). When
  `enable_print_spooler_auto_unbind` is active, dismissing a failed notification
  triggers `createCancelIntent()` to clear the failed job (`NotificationController.java:309-311`).

### 63.26.3 Landscape PDF Scaling and Compose Preview Scaffolding

`PdfManipulationService.applyPrintAttributes()`
(`frameworks/base/packages/PrintSpooler/src/com/android/printspooler/renderer/PdfManipulationService.java:317-366`)
adds a fix behind `com.android.printspooler.flags.fix_printing_to_pdf`
(`trunk_staging` only). It updates both media box and crop box to the target
points and computes uniform scaling. Then it aligns content to the top edge
(respecting RTL layout) and clips to minimal margins.

Android 17 QPR2 also scaffolds a Jetpack Compose replacement for
`PrintActivity`: `PrintPreviewActivity.kt` and `PrintPreviewViewModel.kt`
(`frameworks/base/packages/PrintSpooler/src/com/android/printspooler/ui/`).
In `AndroidManifest.xml:74, 90`, `PrintPreviewActivity` is gated off by
default behind `com.android.printspooler.flags.new_print_preview`. A separate
`RELEASE_INTEGRATED_PRINTSERVICE_ENABLED` build flag
(`build/release/flag_declarations/RELEASE_INTEGRATED_PRINTSERVICE_ENABLED.textproto:1-7`)
also defaults to `false`.

---

## 63.27 BuiltInPrintService Updates (Android 17 QPR2)

The platform's default IPP print service (`packages/services/BuiltInPrintService`)
updates cleartext network configuration, photo media selection, and print flags
in Android 17 QPR2.

### 63.27.1 Network Security Configuration Migration

To align with Android 17's deprecation of `android:usesCleartextTraffic`,
`packages/services/BuiltInPrintService/AndroidManifest.xml:43` replaces
`android:usesCleartextTraffic="true"` with
`android:networkSecurityConfig="@xml/network_security_config"`. The referenced
file permits cleartext traffic for local network IPP printers:

```xml
<!-- packages/services/BuiltInPrintService/res/xml/network_security_config.xml -->
<network-security-config>
    <base-config cleartextTrafficPermitted="true" />
</network-security-config>
```

### 63.27.2 Photo Media-Type Selection via `media-col-ready`

Behind `com.android.bips.flags.use_media_col_ready`
(`packages/services/BuiltInPrintService/flags/flags.aconfig:4-9`, enabled as
`READ_ONLY` in `cp4a`), `BuiltInPrintService` inspects loaded printer trays
before printing photos:

1. **Native IPP parsing**: `ippstatus_capabilities.c:72` requests
   `media-col-ready`, and `parse_getMediaSupported()`
   (`jni/ipphelper/ipphelper.c:1037-1149`) extracts `(mediaSize, mediaType)`
   pairs across sheet and roll sources into `printer_capabilities_t`.
2. **JNI marshaling**: `_convertPrinterCaps_to_Java()`
   (`jni/lib/wprintJNI.c:1006-1036`) populates
   `LocalPrinterCapabilities.mMediaColReadySizeTypePairs`
   (`MediaColReadySizeTypePair[]`, `LocalPrinterCapabilities.java:57`).
3. **Photo selection**: `StartJobTask.getMediaTypeNew()`
   (`StartJobTask.java:368-392`) first checks `supportedMediaTypes` for
   `MEDIA_TYPE_AUTO` and returns `"auto"` when supported. Otherwise, when
   `mDocInfo.getContentType()` is `PrintDocumentInfo.CONTENT_TYPE_PHOTO`
   (`StartJobTask.java:351-358`), it calls
   `MediaTypeUtil.getMediaTypeForPhoto()`
   (`src/com/android/bips/util/MediaTypeUtil.kt:164-181`). That helper filters
   loaded pairs by `mediaSize` and delegates multi-type choices to
   `getPreferredMediaType()` (`MediaTypeUtil.kt:150-162`).
   `getPreferredMediaType()` checks `preferredPhotoOrder` first, then falls
   back through cardstock, stationery, labels, envelope, and transparency lists.
   If no pair matches, `getMediaTypeNew()` falls back to `getMediaTypeOld()`
   (`StartJobTask.java:395-412`).

### 63.27.3 Graduated Flags

In Android 17 QPR2, `BuiltInPrintService` removes three graduated flags from
`packages/services/BuiltInPrintService/flags/flags.aconfig`:
`enable_print_debug_option`, `printing_telemetry`, and `mopria_26q2_fixes`.
Their behaviors now run unconditionally, leaving `use_media_col_ready` as the
only declared flag in that file.

---

## 63.28 Data Leak Prevention Printing Checks (Android 17 QPR2)

Android 17 QPR2 introduces the `@SystemApi` surface for checking print jobs
against Data Leak Prevention (DLP) policies, though enforcement remains
scaffolded and off by default. Everything sits behind
`android.app.dataleakprevention.flags.enable_data_leak_prevention`
(`frameworks/base/core/java/android/app/dataleakprevention/flags.aconfig:4-10`),
which is absent from `cp4a` and `trunk_staging` and defaults to disabled.

The API and system-server plumbing span four components:

- **`TransferAction.ACTION_TYPE_PRINT`**: Defined with value `3`
  (`frameworks/base/core/java/android/app/admin/dataleakprevention/TransferAction.java:72`).
  Its documentation specifies that DLP printing rules match a `SourceMatcher`
  and `EnforcementAction`, while `DestinationMatcher` rules are ignored.
- **`DataLeakPreventionManager.checkPrintingAction()`**: A `@SystemApi`,
  `@UserHandleAware` method requiring `Manifest.permission.CHECK_DATA_LEAK_PREVENTION`
  (`DataLeakPreventionManager.java:196-206`). It forwards `PrintJobInfo` and
  the context user ID over `IDataLeakPreventionManager.checkPrintingAction()`
  (`IDataLeakPreventionManager.aidl:40-41`).
- **`DataLeakPreventionService.checkPrintingAction()`**: Enforces
  `CHECK_DATA_LEAK_PREVENTION` (`DataLeakPreventionService.java:255-260`) and
  delegates to `DataLeakPreventionManagerInternal.checkPrintingAction()`
  (`DataLeakPreventionManagerInternal.java:270-271`).
- **Scaffolded stub status**: In Android 17 QPR2,
  `DataLeakPreventionManagerInternalImpl.checkPrintingAction()`
  (`DataLeakPreventionService.java:715-719`) returns
  `new DataLeakPreventionVerdictAllow()` unconditionally (`TODO` stub). Neither
  `PrintManagerService` nor `PrintSpooler` calls it yet. Enterprise print
  blocking in production still relies on `UserManager.DISALLOW_PRINTING`
  (Section 63.20.3).

---

## Try It

Use a device or emulator running Android 17 QPR2 to observe the print framework
in action.

1. **Inspect live print state.** Open any app with print support (Chrome, Files,
   Photos), start a print, then dump the framework state:

   ```bash
   adb shell dumpsys print
   adb shell dumpsys print --proto > print_state.pb
   ```

   Note the per-user `UserState` sections, the installed and active print
   services, and any cached print jobs. On a multi-user device, confirm the
   command succeeds even when a user lacks the spooler (Section 63.25).

2. **Watch the disabled-services model.** List the print services, then toggle
   one in Settings and re-read the secure setting that persists the choice:

   ```bash
   adb shell settings get secure disabled_print_services
   ```

   Disable a service in Settings. Observe the `ComponentName` in the
   colon-separated list. The *enabled* setting stays empty (Section 63.8.2).

3. **Trace a print job's lifecycle.** Follow a job from `STATE_CREATED` through
   `STATE_QUEUED` to a terminal state. The framework classes gate verbose
   logging on compile-time `DEBUG = false` constants (Section 63.21.2). So
   `setprop log.tag.*` does not help. Instead, poll `dumpsys print` while the
   job progresses. Watch the state field of the cached job change. Also watch
   messages that reach logcat unconditionally:

   ```bash
   adb shell dumpsys print | grep -A3 "print jobs"
   adb logcat | grep -i print
   ```

   On a self-built image, flip `DEBUG` to `true` in `UserState.java` and
   `RemotePrintSpooler.java` to log every state transition.

4. **Inspect Android 17 QPR2 print flags.** Check which printing aconfig flags
   are enabled on the running build:

   ```bash
   adb shell aflags list | grep printing
   ```

   Look for `com.android.bips.flags.use_media_col_ready` and
   `com.android.printspooler.flags.enable_live_update_notifications` in `cp4a`
   builds. On `trunk_staging` builds, check
   `android.print.flags.enable_print_spooler_auto_unbind` and
   `android.print.flags.skip_unneeded_print_cleanup` as well. Because
   `printing_telemetry` graduated in QPR2, dismissing the print preview logs an
   `ABANDONED` `FrameworkPrintJob` atom unconditionally (Section 63.24).

5. **Implement a minimal print service.** Build a `PrintService` subclass that
   reports a fake printer in `onCreatePrinterDiscoverySession()` and completes
   jobs in `onPrintJobQueued()`. Attach a setup intent with
   `PrinterInfo.Builder.setSetupIntent()`. Watch the print dialog block on
   setup before the job is allowed (Section 63.23).

---

## Summary

Android's printing framework is a well-structured system built on four layers.
These layers are the client API (`PrintManager`), the system service
(`PrintManagerService` with per-user `UserState`), the print spooler process
(`com.android.printspooler`), and pluggable print services (`PrintService`).

The `PrintDocumentAdapter` contract between applications and the print framework
ensures content can be re-laid-out for different print attributes, with the
framework always requesting PDF output. The seven-state print job lifecycle
(`CREATED` -> `QUEUED` -> `STARTED` -> `COMPLETED`/`FAILED`/`CANCELED`, with
`BLOCKED` as an intermediate state) provides fine-grained tracking of print
progress.

Printer discovery is handled through `PrinterDiscoverySession`, which supports
lazy capability loading and real-time printer state tracking. The session-based
design ensures that print services only perform expensive network discovery
when the system needs it.

The spooler and print service proxies (`RemotePrintSpooler` and
`RemotePrintService`) handle the complexities of cross-process communication,
including binding lifecycle, timeouts, crash recovery, and deferred command
queuing. The multi-user architecture ensures complete isolation between
users while sharing the underlying framework infrastructure.

Android 17 and 17 QPR2 refine several of these layers. Print services can
publish a per-printer setup activity (`PrinterInfo.Builder.setSetupIntent()`),
which graduated to always-on in QPR2. Telemetry also graduated in QPR2, logging
statsd atoms unconditionally and recording `ABANDONED` preview dismissals.
The spooler is no longer preinstalled on every user, so `dumpsys print` checks
package installation first. `PrintManager.print()` returns `null` instead of
leaking `ActivityNotFoundException` when no dialog activity exists.

In QPR2, `NotificationController` adds Live Update `ProgressStyle`
notifications and elevated failure alerts, while `RemotePrintSpooler` and
`PrintUserStateStore` stage idle auto-unbind and boot-cleanup optimizations in
`trunk_staging`. `BuiltInPrintService` migrates cleartext traffic to a
`networkSecurityConfig` XML file and selects photo media types from IPP
`media-col-ready` attributes. `DataLeakPreventionManager.checkPrintingAction()`
adds `@SystemApi` plumbing behind an off-by-default flag, though its service
implementation remains a stub while `UserManager.DISALLOW_PRINTING` enforces
enterprise policy.
