# Chapter 58: Debugging and Profiling Tools

Android ships a rich arsenal of debugging and profiling tools, most of them
built directly into AOSP.  Aftermarket solutions attach from outside.  These
tools are part of the platform itself.

logd is an init service.  debuggerd is a signal handler compiled into every
native process.  Perfetto data-sources live inside SurfaceFlinger, ART, and the
kernel.  dumpsys talks to every registered Binder service.

This chapter walks through each tool layer by
layer.  It starts at the source code that implements the tools in the tree.
It continues to the command-line invocations and analysis workflows that
platform engineers use every day.

---

## 58.1 Debugging Architecture Overview

### 58.1.1 The Full Debugging Stack

Android's debugging infrastructure spans every layer of the system -- from
kernel tracepoints at the bottom to Android Studio's GUI at the top.  The
following diagram provides the 30,000-foot view.

```mermaid
graph TB
    subgraph "Developer Workstation"
        AS["Android Studio Profiler"]
        CLI["adb + CLI tools"]
        PerfUI["Perfetto UI (ui.perfetto.dev)"]
        WS["Winscope"]
    end

    subgraph "Host Tools"
        ADB["adb server"]
        SP_HOST["simpleperf report / FlameGraph"]
        TP["trace_processor_shell"]
    end

    subgraph "On-Device User Space"
        LOGD["logd"]
        TRACED["traced / traced_probes"]
        SIMPRF["simpleperf record"]
        HEAPPROFD["heapprofd"]
        DEBUGGERD["debuggerd / crash_dump"]
        TOMBSTONED["tombstoned"]
        DUMPSYS["dumpsys"]
        DUMPSTATE["dumpstate"]
        BUGREPORT["bugreport / bugreportz"]
    end

    subgraph "Framework Services"
        AMS["ActivityManagerService"]
        WMS["WindowManagerService"]
        SF["SurfaceFlinger"]
        SS["System Services (via Binder)"]
    end

    subgraph "Kernel"
        PERF_EVENTS["perf_events subsystem"]
        FTRACE["ftrace / tracefs"]
        KLOG["printk / kmsg"]
        PTRACE["ptrace"]
    end

    AS --> ADB
    CLI --> ADB
    PerfUI --> TP

    ADB --> LOGD
    ADB --> TRACED
    ADB --> SIMPRF
    ADB --> DUMPSYS
    ADB --> BUGREPORT
    ADB --> DEBUGGERD

    LOGD --> KLOG
    TRACED --> FTRACE
    SIMPRF --> PERF_EVENTS
    HEAPPROFD --> TRACED
    DEBUGGERD --> PTRACE
    DEBUGGERD --> TOMBSTONED
    DUMPSYS --> SS
    DUMPSTATE --> DUMPSYS
    DUMPSTATE --> LOGD

    WS --> SF
    WS --> WMS

    SP_HOST --> SIMPRF
    TP --> TRACED
```

### 58.1.2 Design Principles

Several recurring themes run through AOSP's debugging tools:

1. **Always-on low-overhead instrumentation.** logd runs on every device;
   atrace markers are compiled into framework code; debuggerd signal handlers
   are registered in every native process.  The overhead is zero or near-zero
   until someone starts listening.

2. **Separation of collection and analysis.** Perfetto separates `traced`
   (collection) from `trace_processor` (analysis).  simpleperf separates
   `record` from `report`.  This allows collection on resource-constrained
   devices and analysis on powerful workstations.

3. **Protobuf-first wire formats.** Tombstones, Perfetto traces, and
   bugreports all use protobuf for structured data, with text rendering as a
   presentation layer.

4. **Privilege minimization.** crash_dump drops capabilities after reading
   registers; logd checks credentials before serving log data; heapprofd uses
   SELinux to constrain which processes it can profile.

5. **Service-manager integration.** dumpsys enumerates services through
   `IServiceManager`, and each service implements its own `dump()` method --
   providing a uniform diagnostic interface across hundreds of subsystems.

### 58.1.3 Tool Selection Guide

```mermaid
flowchart TD
    START["What are you debugging?"]
    START --> Q1{"App crash?"}
    Q1 -- "Native crash" --> TOMB["Read tombstone"]
    Q1 -- "Java crash" --> LOGCAT1["logcat: search for FATAL EXCEPTION"]
    Q1 -- "ANR" --> ANR["Read /data/anr/anr_* dump files"]

    START --> Q2{"Performance issue?"}
    Q2 -- "CPU bound" --> SIMPLEPERF["simpleperf record + report"]
    Q2 -- "GPU bound" --> GPU["RenderDoc / GAPID"]
    Q2 -- "Jank / frame drops" --> PERFETTO["Perfetto system trace"]
    Q2 -- "Memory leak" --> HEAP["heapprofd / Android Studio Memory Profiler"]

    START --> Q3{"System behavior?"}
    Q3 -- "Service state" --> DUMPSYS["dumpsys {service}"]
    Q3 -- "Window layout" --> WINSCOPE["Winscope"]
    Q3 -- "Full system snapshot" --> BUG["bugreportz"]
    Q3 -- "Log messages" --> LOGCAT2["logcat"]

    START --> Q4{"Kernel issue?"}
    Q4 -- "Scheduler" --> PERFETTO2["Perfetto + ftrace sched events"]
    Q4 -- "I/O" --> PERFETTO3["Perfetto + block I/O events"]
    Q4 -- "Driver" --> FTRACE["ftrace directly"]
```

### 58.1.4 Common Transport Mechanisms

All debugging data must get off the device.  The primary transports are:

| Transport | Used by | Mechanism |
|-----------|---------|-----------|
| `adb logcat` | logd | Socket `/dev/socket/logdr` |
| `adb shell perfetto` | Perfetto | Writes to `/data/misc/perfetto-traces/` |
| `adb pull` | Tombstones | Files in `/data/tombstones/` |
| `adb bugreport` | dumpstate | Zip streamed over adb |
| `adb jdwp` | Java debugger | JDWP protocol over adb |
| `adb forward` | Various profilers | TCP port forwarding |

For wireless ADB pairing, `use_pairing_server_v2`
(`frameworks/base/services/core/jni/adb/flags.aconfig:5-9`, enabled in `cp3a`)
enables `PairingServerV2Impl` (`PairingServerV2Impl.cpp:40-44`). When both the
flag and `PairingServerFeature::kAdbPairingServerFeatureV2` are true,
`CreatePairingServer()` (`IPairingServer.cpp:36-40`) selects V2 over V1.

---

## 58.2 Logcat and the Logging Subsystem

### 58.2.1 Architecture Overview

Android's logging system is one of the oldest and most heavily used
debugging facilities in the platform.  Every `Log.d()` call from Java, every
`ALOGD()` macro from C++, and every `printk()` from the kernel ultimately
flows through the `logd` daemon.

```mermaid
graph LR
    subgraph "Log Producers"
        APP["App (android.util.Log)"]
        FW["Framework (Slog)"]
        NATIVE["Native (ALOG*)"]
        KERNEL["Kernel (printk)"]
    end

    subgraph "Transport"
        LOGDW["/dev/socket/logdw<br/>(write socket)"]
        KMSG["/proc/kmsg"]
    end

    subgraph "logd Daemon"
        LL["LogListener"]
        LK["LogKlog"]
        LB["LogBuffer"]
        LS["LogStatistics"]
        COMP["CompressionEngine<br/>(Zstd/Zlib)"]
        PL["PruneList"]
        LR["LogReader"]
        CL["CommandListener"]
    end

    subgraph "Log Consumers"
        LOGCAT["logcat"]
        DUMPST["dumpstate"]
        APP2["App (logcat -f)"]
    end

    APP --> LOGDW
    FW --> LOGDW
    NATIVE --> LOGDW
    KERNEL --> KMSG

    LOGDW --> LL
    KMSG --> LK

    LL --> LB
    LK --> LB
    LB --> LS
    LB --> COMP
    LB --> PL
    LB --> LR

    CL --> LB

    LR --> LOGCAT
    LR --> DUMPST
    LR --> APP2
```

### 58.2.2 Log Buffers and Log IDs

logd maintains several independent ring buffers, each identified by a
`log_id_t` enumeration value:

| Buffer | log_id_t | Default size | Purpose |
|--------|----------|-------------|---------|
| **main** | `LOG_ID_MAIN` | 256 KB | General application logging |
| **system** | `LOG_ID_SYSTEM` | 256 KB | Framework/system logging |
| **radio** | `LOG_ID_RADIO` | 256 KB | Telephony stack |
| **events** | `LOG_ID_EVENTS` | 256 KB | Binary event logging |
| **crash** | `LOG_ID_CRASH` | 256 KB | Crash/ANR traces |
| **kernel** | `LOG_ID_KERNEL` | 256 KB | Kernel messages (via kmsg) |
| **security** | `LOG_ID_SECURITY` | 256 KB | Security audit events |

The size constants are defined in `system/logging/logd/LogSize.h`:

```cpp
// system/logging/logd/LogSize.h
static constexpr size_t kDefaultLogBufferSize = 256 * 1024;
static constexpr size_t kLogBufferMinSize = 64 * 1024;
static constexpr size_t kLogBufferMaxSize = 256 * 1024 * 1024;
```

Buffer sizes can be adjusted at runtime with `logcat -G <size>` or by
setting system properties like `persist.logd.size.main`.  The function
`GetBufferSizeFromProperties()` reads these properties during `LogBuffer::Init()`.

### 58.2.3 The LogBuffer Interface

The `LogBuffer` class in `system/logging/logd/LogBuffer.h` defines the
abstract interface that all buffer implementations must satisfy:

```cpp
// system/logging/logd/LogBuffer.h
class LogBuffer {
  public:
    virtual ~LogBuffer() {}
    virtual void Init() = 0;

    virtual int Log(log_id_t log_id, log_time realtime, uid_t uid, pid_t pid,
                    pid_t tid, const char* msg, uint16_t len) = 0;

    virtual std::unique_ptr<FlushToState> CreateFlushToState(
        uint64_t start, LogMask log_mask) = 0;
    virtual bool FlushTo(
        LogWriter* writer, FlushToState& state,
        const std::function<FilterResult(log_id_t, pid_t, uint64_t,
                                         log_time)>& filter) = 0;

    virtual bool Clear(log_id_t id, uid_t uid) = 0;
    virtual size_t GetSize(log_id_t id) = 0;
    virtual bool SetSize(log_id_t id, size_t size) = 0;
    virtual uint64_t sequence() const = 0;
};
```

Key design points:

- **`Log()`** is the write path.  It receives a pre-validated message with
  identity information (uid, pid, tid) from the kernel socket credentials.

- **`FlushTo()`** is the read path.  It iterates the buffer using
  `FlushToState` to maintain position across calls, and applies a filter
  callback that returns `FilterResult::kSkip`, `kStop`, or `kWrite`.

- **`LogMask`** is a bitmask (`uint32_t`) selecting which buffers a reader
  wants.  The constant `kLogMaskAll = 0xFFFFFFFF` selects everything.

### 58.2.4 LogBufferElement: The Unit of Storage

Each log message is stored as a `LogBufferElement`, defined in
`system/logging/logd/LogBufferElement.h`:

```cpp
// system/logging/logd/LogBufferElement.h
class __attribute__((packed)) LogBufferElement {
  public:
    LogBufferElement(log_id_t log_id, log_time realtime, uid_t uid,
                     pid_t pid, pid_t tid, uint64_t sequence,
                     const char* msg, uint16_t len);

    uint32_t GetTag() const;
    bool FlushTo(LogWriter* writer);
    LogStatisticsElement ToLogStatisticsElement() const;

    log_id_t log_id() const;
    uid_t uid() const;
    pid_t pid() const;
    pid_t tid() const;
    uint16_t msg_len() const;
    const char* msg() const;
    uint64_t sequence() const;
    log_time realtime() const;

  private:
    const uint32_t uid_;
    const uint32_t pid_;
    const uint32_t tid_;
    uint64_t sequence_;
    log_time realtime_;
    char* msg_;
    const uint16_t msg_len_;
    const uint8_t log_id_;
};
```

The `__attribute__((packed))` ensures minimal memory overhead -- every byte
counts when you are storing hundreds of thousands of messages.  The element
is designed to match the incoming packet layout on the socket.

When flushing to a reader, `FlushTo()` constructs a `logger_entry` header:

```cpp
// system/logging/logd/LogBufferElement.cpp
bool LogBufferElement::FlushTo(LogWriter* writer) {
    struct logger_entry entry = {};
    entry.hdr_size = sizeof(struct logger_entry);
    entry.lid = log_id_;
    entry.pid = pid_;
    entry.tid = tid_;
    entry.uid = uid_;
    entry.sec = realtime_.tv_sec;
    entry.nsec = realtime_.tv_nsec;
    entry.len = msg_len_;
    return writer->Write(entry, msg_);
}
```

### 58.2.5 Log Ingestion: LogListener and LogKlog

Two distinct pathways bring log messages into logd:

**LogListener** (`system/logging/logd/LogListener.h`) receives messages from
user-space processes via the Unix domain socket `/dev/socket/logdw`.  It
supports both synchronous reads and io_uring for higher throughput:

```cpp
// system/logging/logd/LogListener.h
class LogListener {
  public:
    explicit LogListener(LogBuffer* buf);
    bool StartListener();
  private:
    void HandleDataUring();
    void HandleDataSync();
    void ProcessBuffer(struct ucred* cred, void* buffer, ssize_t n);
    bool InitializeUring();
    std::unique_ptr<IOUringSocketHandler> uring_listener_;
    int socket_;
    LogBuffer* logbuf_;
};
```

The `ProcessBuffer()` method extracts the sender's credentials (`uid`, `gid`,
`pid`) from the socket ancillary data (`SCM_CREDENTIALS`).  This makes
sure that log messages cannot be spoofed.

**LogKlog** (`system/logging/logd/LogKlog.h`) reads kernel messages from
`/proc/kmsg` (it opens `/dev/kmsg` only write-only, for logd's own dmesg
output) and injects them into the `LOG_ID_KERNEL` buffer.  It also
handles monotonic-to-realtime clock conversion:

```cpp
// system/logging/logd/LogKlog.h
class LogKlog : public SocketListener {
    static log_time correction;
  public:
    static void convertMonotonicToReal(log_time& real) {
        real += correction;
    }
  protected:
    log_time sniffTime(const char*& buf, ssize_t len, bool reverse);
    pid_t sniffPid(const char*& buf, ssize_t len);
};
```

### 58.2.6 Log Reading: LogReader and LogReaderThread

The read side of logd serves clients that connect to `/dev/socket/logdr`.
`LogReader` (`system/logging/logd/LogReader.h`) extends `SocketListener`
and creates a `LogReaderThread` for each connected client:

```cpp
// system/logging/logd/LogReader.h
class LogReader : public SocketListener {
  public:
    explicit LogReader(LogBuffer* logbuf, LogReaderList* reader_list);
  protected:
    virtual bool onDataAvailable(SocketClient* cli);
  private:
    LogBuffer* log_buffer_;
    LogReaderList* reader_list_;
};
```

Each `LogReaderThread` maintains its own read position and filter criteria:

```mermaid
sequenceDiagram
    participant Client as logcat
    participant LR as LogReader
    participant LRT as LogReaderThread
    participant LB as LogBuffer

    Client->>LR: connect to /dev/socket/logdr
    LR->>LRT: create(log_mask, pid, start_time, tail)
    loop Continuous reading
        LRT->>LB: FlushTo(writer, state, filter)
        LB-->>LRT: FilterResult per entry
        LRT-->>Client: logger_entry + message
    end
    Note over LRT: Blocks on condition variable until new log arrives
    LB->>LRT: TriggerReader() via NotifyNewLog()
```

Key fields in `LogReaderThread` (from `system/logging/logd/LogReaderThread.h`):

- **`tail_`**: For `-t N` / `-T N` mode, the number of recent lines to show.
- **`pid_`**: Optional PID filter (for `logcat --pid=<pid>`).
- **`non_block_`**: When true, disconnect after dumping (for `logcat -d`).
- **`skip_ahead_[]`**: Per-buffer skip counts used when the buffer overflows
  and old entries are pruned while a reader is still referencing them.

- **`deadline_`**: CLOCK_MONOTONIC deadline for log wrapping operations.

### 58.2.7 The CommandListener: Control Interface

The `CommandListener` (`system/logging/logd/CommandListener.h`) provides a
control socket at `/dev/socket/logd` for administrative commands.  It uses a
macro-based pattern to register command handlers:

```cpp
// system/logging/logd/CommandListener.h
#define LogCmd(name, command_string)                                \
    class name##Cmd : public FrameworkCommand {                     \
      public:                                                       \
        explicit name##Cmd(CommandListener* parent)                 \
            : FrameworkCommand(#command_string), parent_(parent) {} \
        int runCommand(SocketClient* c, int argc, char** argv);    \
      private:                                                      \
        CommandListener* parent_;                                   \
    }

    LogCmd(Clear, clear);
    LogCmd(GetBufSize, getLogSize);
    LogCmd(SetBufSize, setLogSize);
    LogCmd(GetStatistics, getStatistics);
    LogCmd(GetPruneList, getPruneList);
    LogCmd(SetPruneList, setPruneList);
    LogCmd(GetEventTag, getEventTag);
    LogCmd(Reinit, reinit);
```

These commands back the `logcat` administrative operations:

| Command | logcat equivalent | Purpose |
|---------|------------------|---------|
| `clear` | `logcat -c` | Clear a buffer |
| `getLogSize` | `logcat -g` | Query buffer size |
| `setLogSize` | `logcat -G <size>` | Resize a buffer |
| `getStatistics` | `logcat -S` | Per-UID/PID statistics |
| `getPruneList` | `logcat -p` | List prune rules |
| `setPruneList` | `logcat -P '<rules>'` | Set prune rules |

### 58.2.8 Log Statistics and Pruning

When a buffer fills up, logd must decide what to drop.  The `LogStatistics`
class (`system/logging/logd/LogStatistics.h`) maintains per-UID, per-PID,
per-TID, and per-tag counters:

```cpp
// system/logging/logd/LogStatistics.h  (simplified)
class LogStatistics {
    size_t mSizes[LOG_ID_MAX];
    size_t mElements[LOG_ID_MAX];

    // Per-buffer, per-UID size tracking
    typedef LogHashtable<uid_t, UidEntry> uidTable_t;
    uidTable_t uidTable[LOG_ID_MAX];

    // Per-buffer, per-PID tracking for system processes
    typedef LogHashtable<pid_t, PidEntry> pidSystemTable_t;
    pidSystemTable_t pidSystemTable[LOG_ID_MAX];

    // Global pid-to-uid and tid-to-uid maps
    typedef LogHashtable<pid_t, PidEntry> pidTable_t;
    pidTable_t pidTable;
    typedef LogHashtable<pid_t, TidEntry> tidTable_t;
    tidTable_t tidTable;

    // Tag tracking
    typedef LogHashtable<uint32_t, TagEntry> tagTable_t;
    tagTable_t tagTable;
    tagTable_t securityTagTable;
};
```

The `PruneList` class works alongside statistics to implement smart pruning:

```mermaid
flowchart TD
    A["Buffer full"] --> B{"High-priority prune rules?"}
    B -- Yes --> C["Remove entries matching high-priority rules first"]
    B -- No --> D{"worst_uid_enabled?"}
    D -- Yes --> E["Find UID consuming most space"]
    E --> F["Remove oldest entries from that UID"]
    D -- No --> G["Remove oldest entries globally"]
    C --> H{"Buffer still full?"}
    F --> H
    G --> H
    H -- Yes --> B
    H -- No --> I["Done"]
```

### 58.2.9 Buffer Size Configuration in Detail

The buffer size initialization logic in `system/logging/logd/LogSize.cpp`
reveals important platform-specific behavior:

```cpp
// system/logging/logd/LogSize.cpp
size_t GetBufferSizeFromProperties(log_id_t log_id) {
    static const bool isDebuggable =
        android::base::GetBoolProperty("ro.debuggable", false);
    if (isDebuggable) {
        static const bool mayOverride = isAllowedToOverrideBufferSize();
        if (mayOverride) {
            if (auto size = GetBufferSizePropertyOverride(log_id)) {
                return *size;
            }
        }
    } else {
        static const bool isLowRam =
            android::base::GetBoolProperty("ro.config.low_ram", false);
        if (isLowRam) {
            return kLogBufferMinSize;  // 64 KB for low-RAM devices
        }
    }
    return kDefaultLogBufferSize;  // 256 KB
}
```

The property lookup follows a priority chain:

```mermaid
flowchart TD
    A["GetBufferSizeFromProperties(log_id)"]
    A --> B{"ro.debuggable == true?"}
    B -- Yes --> C{"Automotive or Desktop?"}
    C -- Yes --> D["Check persist.logd.size.{buffer}"]
    D -- Found --> E["Use custom size"]
    D -- Not found --> F["Check ro.logd.size.{buffer}"]
    F -- Found --> E
    F -- Not found --> G["Check persist.logd.size"]
    G -- Found --> E
    G -- Not found --> H["Check ro.logd.size"]
    H -- Found --> E
    H -- Not found --> I["Use default: 256 KB"]

    C -- No --> I
    B -- No --> J{"ro.config.low_ram == true?"}
    J -- Yes --> K["Use minimum: 64 KB"]
    J -- No --> I
```

This design addresses a real problem documented in the source.  Overly large
custom log sizes combined with compressed logging can cause logcat to time
out during bugreport collection (see comment referencing b/196856709).

### 58.2.10 Compression

logd supports compressed storage via the `CompressionEngine` hierarchy
(`system/logging/logd/CompressionEngine.h`):

```cpp
// system/logging/logd/CompressionEngine.h
class CompressionEngine {
  public:
    static CompressionEngine& GetInstance();
    virtual bool Compress(SerializedData& in, size_t data_length,
                          SerializedData& out) = 0;
    virtual bool Decompress(SerializedData& in, SerializedData& out) = 0;
};

class ZstdCompressionEngine : public CompressionEngine { ... };
class ZlibCompressionEngine : public CompressionEngine { ... };
```

Zstd compression is the default on modern devices, providing roughly 3-5x
compression ratios on typical log streams while adding minimal CPU overhead.

The `LogStatistics` class tracks both compressed and uncompressed sizes
independently.  The `Sizes()` method returns the compressed size (actual
memory consumed), while `SizeReadable()` returns the uncompressed size (what
users expect):

```cpp
// system/logging/logd/LogStatistics.h
size_t Sizes(log_id_t id) const {
    auto lock = std::lock_guard{lock_};
    if (overhead_[id]) {
        return *overhead_[id];  // compressed size
    }
    return mSizes[id];
}

size_t SizeReadable(log_id_t id) const {
    auto lock = std::lock_guard{lock_};
    return mSizes[id];  // uncompressed size
}
```

### 58.2.11 Audit Logging: LogAudit

The `LogAudit` class (`system/logging/logd/LogAudit.h`) handles SELinux
audit messages from the kernel's audit subsystem:

```cpp
// system/logging/logd/LogAudit.h
class LogAudit : public SocketListener {
    LogBuffer* logbuf;
    int fdDmesg;
    bool main;     // log to main buffer
    bool events;   // log to events buffer
  public:
    LogAudit(LogBuffer* buf, int fdDmesg);
    int log(char* buf, size_t len);
  private:
    std::string denialParse(const std::string& denial,
                            char terminator,
                            const std::string& search_term);
    std::string auditParse(const std::string& string, uid_t uid);
};
```

LogAudit parses kernel audit messages (SELinux denials, capability checks)
and routes them into the appropriate log buffers.  The `denialParse()` method
extracts structured fields from raw denial strings, making them searchable
through logcat.

### 58.2.12 Event Log Tags: LogTags

The `LogTags` class (`system/logging/logd/LogTags.h`) manages the mapping
between numeric event tag IDs and their human-readable names/formats:

```cpp
// system/logging/logd/LogTags.h
class LogTags {
    android::RWLock rwlock;

    // key is Name + "+" + Format
    std::unordered_map<std::string, uint32_t> key2tag;

    // UID-based access control for tags
    typedef std::unordered_set<uid_t> uid_list;
    std::unordered_map<uint32_t, uid_list> tag2uid;

    std::unordered_map<uint32_t, std::string> tag2name;
    std::unordered_map<uint32_t, std::string> tag2format;

    static const size_t max_per_uid = 256;  // Cap on tags per uid
    std::unordered_map<uid_t, size_t> uid2count;

  public:
    static const char system_event_log_tags[];
    static const char dynamic_event_log_tags[];
    static const char debug_event_log_tags[];

    const char* tagToName(uint32_t tag) const;
    const char* tagToFormat(uint32_t tag) const;
    uint32_t nameToTag(const char* name) const;
};
```

Tag sources include:

- **System tags**: `/system/etc/event-log-tags` (built from source)
- **Dynamic tags**: `/dev/event-log-tags` (runtime-registered)
- **Debug tags**: `/data/misc/logd/event-log-tags` (userdebug/eng only)

The per-UID cap of 256 tags prevents any single application from exhausting
the tag namespace.

### 58.2.13 Log Levels and Filtering

Android defines the following log levels, in order of increasing severity:

| Level | Integer | Macro | Java constant |
|-------|---------|-------|--------------|
| Verbose | 2 | `ALOGV` | `Log.VERBOSE` |
| Debug | 3 | `ALOGD` | `Log.DEBUG` |
| Info | 4 | `ALOGI` | `Log.INFO` |
| Warn | 5 | `ALOGW` | `Log.WARN` |
| Error | 6 | `ALOGE` | `Log.ERROR` |
| Fatal | 7 | `LOG_ALWAYS_FATAL` / `ALOG_ASSERT` | `Log.ASSERT` |

In production builds, `ALOGV` calls are compiled out entirely (they expand
to `if (false)` blocks), so there is zero cost for verbose logging in release
builds.

**Filtering with logcat:**

```bash
# Show only error and above from tag "MyApp"
adb logcat MyApp:E *:S

# Show with threadtime format (default)
adb logcat -v threadtime

# Show with color
adb logcat -v color

# Filter by PID
adb logcat --pid=1234

# Filter by UID
adb logcat --uid=10042

# Regular expression filter
adb logcat -e "Exception|Error"

# Show recent N lines then exit
adb logcat -t 100

# Print and exit (don't block)
adb logcat -d
```

### 58.2.14 Structured Logging with EventLog

For machine-parseable logging, Android provides the EventLog system.
Events are defined in `system/logging/logd/event.logtags` and logged
as binary data rather than text strings:

```
# Tag number, tag name, format
# Format: (name|type), where type:
#   1: int
#   2: long
#   3: string
#   4: list
1003  auditd     (avc|3)
1004  chatty     (dropped|3)
1005  tag_def    (tag|1),(name|3),(format|3)
```

(These three entries are the complete contents of logd's own
`event.logtags`; the framework contributes many more tags through
`frameworks/base/services/core/java/com/android/server/EventLogTags.logtags`
and similar per-module files.)

Advantages of structured logging:

- Smaller on-wire size (no string formatting overhead)
- Machine-parseable without regex
- Tag-based aggregation in logcat statistics
- Integration with metrics collection

### 58.2.15 Permissions and Security

Log access is controlled at multiple layers:

1. **Write-side**: Any process can write to the main and system buffers.
   Writing to the security buffer requires `LOG_ID_SECURITY` permission,
   checked in `clientCanWriteSecurityLog()`.

2. **Read-side**: The function `clientHasLogCredentials()` in
   `system/logging/logd/LogPermissions.h` checks whether a connecting
   client is authorized:

```cpp
// system/logging/logd/LogPermissions.h
bool clientHasLogCredentials(uid_t uid, gid_t gid, pid_t pid);
bool clientHasLogCredentials(SocketClient* cli);
bool clientCanWriteSecurityLog(uid_t uid, gid_t gid, pid_t pid);
bool clientIsExemptedFromUserConsent(SocketClient* cli);
```

3. **Binder approval**: The `LogdNativeService` provides a Binder interface
   for `approve`/`decline` decisions on pending reader threads, allowing the
   system to gate log access through AppOps:

```cpp
// system/logging/logd/LogdNativeService.cpp
android::binder::Status LogdNativeService::approve(
    int32_t uid, int32_t gid, int32_t pid, int32_t fd) {
    reader_list_->HandlePendingThread(uid, gid, pid, fd, true);
    return android::binder::Status::ok();
}
```

### 58.2.16 Logcat Command Reference

| Command | Description |
|---------|-------------|
| `logcat` | Stream all log buffers |
| `logcat -b <buffer>` | Select buffer (main, system, radio, events, crash) |
| `logcat -c` | Clear selected buffers |
| `logcat -g` | Display buffer sizes |
| `logcat -G <size>` | Set buffer size (e.g., `16M`) |
| `logcat -S` | Show per-UID/PID statistics |
| `logcat -p` | Show prune rules |
| `logcat -P '<rules>'` | Set prune rules |
| `logcat -v <format>` | Set output format (brief, process, tag, thread, threadtime, time, color, epoch, monotonic, uid, long, raw) |
| `logcat -d` | Dump and exit (non-blocking) |
| `logcat -t <count>` | Show last N lines and exit |
| `logcat -T '<time>'` | Show lines since timestamp |
| `logcat --pid=<pid>` | Filter by process ID |
| `logcat --uid=<uid>` | Filter by user ID |
| `logcat -e '<regex>'` | Filter by regular expression |
| `logcat -f <file>` | Log to file |
| `logcat -r <kbytes>` | Rotate log every N KB |
| `logcat -n <count>` | Number of rotated logs to keep |
| `logcat --wrap` | Sleep and print when wrapping |

---

## 58.3 Perfetto: System-Wide Tracing

### 58.3.1 Architecture

Perfetto is Android's system-wide tracing framework, replacing the legacy
`systrace` tool.  Its architecture follows a producer-consumer model where
multiple data sources write trace packets to a centralized tracing service.

```mermaid
graph TB
    subgraph "Trace Consumers"
        CMDLINE["perfetto CLI"]
        SDK["Tracing SDK<br/>(in-process)"]
        UI["Perfetto UI"]
    end

    subgraph "Tracing Service (traced)"
        SVC["TracingServiceImpl"]
        SMB["Shared Memory Buffers"]
        CFG["TraceConfig"]
    end

    subgraph "Data Sources / Producers"
        subgraph "traced_probes"
            FT["FtraceDataSource"]
            PS["ProcessStatsDataSource"]
            SYS["SysStatsDataSource"]
            PKG["PackagesListDataSource"]
        end
        subgraph "Framework Producers"
            SF_P["SurfaceFlinger"]
            ART_P["ART Runtime"]
            HWUI_P["HWUI (RenderThread)"]
        end
        subgraph "Kernel"
            FTRACE_K["ftrace ring buffer"]
            PERF_K["perf_event_open"]
        end
    end

    CMDLINE --> SVC
    SDK --> SVC
    UI --> SVC

    SVC <--> SMB

    FT --> SMB
    PS --> SMB
    SYS --> SMB
    PKG --> SMB
    SF_P --> SMB
    ART_P --> SMB
    HWUI_P --> SMB

    FT --> FTRACE_K
```

The source code lives in `external/perfetto/` with the following structure:

| Directory | Contents |
|-----------|----------|
| `src/traced/` | The tracing daemon (`traced`) |
| `src/traced/service/` | Core service implementation |
| `src/traced/probes/` | Built-in data source producers |
| `src/tracing/` | Tracing SDK and client library |
| `src/trace_processor/` | SQL-based trace analysis engine |
| `src/perfetto_cmd/` | The `perfetto` command-line tool |
| `src/profiling/` | heapprofd and perf profiling |
| `protos/perfetto/trace/` | Protobuf definitions for trace packets |
| `include/perfetto/tracing/` | Public C++ tracing API |

### 58.3.2 The Tracing Service: traced

The tracing service (`traced`) is the central coordinator.  It:

1. Accepts connections from producers (data sources) and consumers (trace
   sessions).

2. Manages shared-memory buffers between producers and the service.
3. Applies the `TraceConfig` to select which data sources to enable.
4. Handles trace output (file, streaming, or in-memory).

The service runs as a persistent daemon, started by init:

```
# external/perfetto/perfetto.rc (simplified)
service traced /system/bin/traced
    class late_start
    disabled
    socket traced_consumer stream 0666 root root
    socket traced_producer stream 0666 root root
    user nobody
    group nobody
    task_profiles ProcessCapacityHigh
    capabilities SYS_NICE
```

### 58.3.3 Data Sources

Perfetto's power comes from its extensible data source model.  Each data
source is a plugin that produces trace packets in protobuf format.

**Built-in data sources** (from `traced_probes`):

| Data Source | Category | What it captures |
|-------------|----------|-----------------|
| `linux.ftrace` | Kernel | Scheduling, I/O, memory, custom tracepoints |
| `linux.process_stats` | Process | /proc-based process/thread stats |
| `linux.sys_stats` | System | /proc/stat, /proc/meminfo, /proc/vmstat |
| `linux.system_info` | System | CPU info, kernel version |
| `android.packages_list` | Android | Installed packages mapping |
| `android.log` | Android | Logcat integration |

(GPU memory tracking is available as the `android.gpu.memory` data source,
but it is registered by gpuservice's `GpuMemTracer` as an independent
Perfetto producer, not by `traced_probes`.)

In Android 17 QPR2, `ActivityManagerService` also registers
`ProcessStateDataSource` under `"android.process_state"`
(`frameworks/base/services/core/java/com/android/server/am/ProcessStateDataSource.java`).
When a tracing session stops, it snapshots every running process's
`proc_state`, OOM score, and capability flags into
`AndroidProcessStateSnapshot` packets.  It also records freezer residency into
`AndroidFreezerStateSnapshot` packets.  In Perfetto's `android_process_state`
plugin
(`external/perfetto/src/trace_processor/plugins/android_process_state/android_process_state_tracker.cc:171-225,247-261`),
`ComputeInitialProcessStates()` joins `AndroidProcessStateSnapshot` with the
earliest process-state deltas to reconstruct initial process states.  For
freezer state, `EmitInitialFreezerRow()` emits initial rows solely from
`freezer_dump_` (`unfreeze_reason`) without joining `AndroidFreezerEvent`.

**Framework data sources** (atrace-integrated):

| Category tag | Framework component |
|-------------|-------------------|
| `gfx` | SurfaceFlinger, HWUI |
| `view` | View system |
| `wm` | WindowManager |
| `am` | ActivityManager |
| `audio` | AudioFlinger |
| `video` | MediaCodec |
| `camera` | CameraService |
| `input` | InputDispatcher |
| `res` | Resource loading |
| `dalvik` | ART VM |
| `binder_driver` | Binder kernel driver |
| `sched` | CPU scheduler |
| `freq` | CPU frequency |
| `idle` | CPU idle states |
| `disk` | Disk I/O |

### 58.3.4 Trace Configuration

A Perfetto trace session is configured with a `TraceConfig` protobuf.
Here is a representative configuration for debugging frame drops:

```protobuf
# jank_trace.pbtxt
buffers {
    size_kb: 131072
    fill_policy: RING_BUFFER
}
data_sources {
    config {
        name: "linux.ftrace"
        ftrace_config {
            ftrace_events: "sched/sched_switch"
            ftrace_events: "sched/sched_waking"
            ftrace_events: "power/cpu_frequency"
            ftrace_events: "power/cpu_idle"
            ftrace_events: "power/suspend_resume"
            atrace_categories: "gfx"
            atrace_categories: "view"
            atrace_categories: "wm"
            atrace_categories: "am"
            atrace_categories: "input"
            atrace_apps: "*"
        }
    }
}
data_sources {
    config {
        name: "linux.process_stats"
        process_stats_config {
            scan_all_processes_on_start: true
            proc_stats_poll_ms: 1000
        }
    }
}
duration_ms: 10000
```

Running the trace:

```bash
# Record a 10-second trace
adb shell perfetto -c /data/local/tmp/jank_trace.pbtxt \
    -o /data/misc/perfetto-traces/trace.perfetto-trace

# Pull the trace
adb pull /data/misc/perfetto-traces/trace.perfetto-trace .
```

### 58.3.5 atrace Integration

Perfetto integrates with the legacy `atrace` system through the ftrace
data source.  When `atrace_categories` are specified in the config,
`traced_probes` enables the corresponding atrace categories, which in turn
enable `ATRACE_BEGIN()`/`ATRACE_END()` markers in framework code.

The flow is:

```mermaid
sequenceDiagram
    participant Perfetto as perfetto CLI
    participant Traced as traced
    participant Probes as traced_probes
    participant Atrace as atrace
    participant Ftrace as /sys/kernel/tracing

    Perfetto->>Traced: StartTracing(config)
    Traced->>Probes: SetupDataSource("linux.ftrace")
    Probes->>Atrace: Enable categories (gfx, view, ...)
    Atrace->>Ftrace: Set trace_marker enable
    Atrace-->>Probes: Categories enabled

    Note over Ftrace: Framework code writes ATRACE_BEGIN/END markers

    Probes->>Ftrace: Read ftrace ring buffer
    Probes->>Traced: Write trace packets to SMB

    Perfetto->>Traced: StopTracing
    Traced->>Probes: TeardownDataSource
    Probes->>Atrace: Disable categories
```

### 58.3.6 The Trace Processor and SQL Queries

Perfetto's `trace_processor` is a powerful analysis engine that imports trace
files and exposes them as a SQL database.  It lives in
`external/perfetto/src/trace_processor/`.

Key tables and views:

| Table/View | Contents |
|------------|----------|
| `slice` | All trace events (begin/end pairs) |
| `thread_slice` | Slices associated with threads |
| `process` | Process metadata (pid, name, uid) |
| `thread` | Thread metadata (tid, name, process) |
| `sched_slice` | CPU scheduler events |
| `counter` | Counter values (CPU freq, memory, etc.) |
| `android_logs` | Logcat entries |
| `ftrace_event` | Raw ftrace events |
| `args` | Key-value arguments on slices |
| `metadata` | Trace-level metadata |

**Example SQL queries:**

```sql
-- Find the longest main-thread slices (potential jank sources)
SELECT
    ts,
    dur / 1e6 as dur_ms,
    name
FROM slice
WHERE track_id IN (
    SELECT id FROM thread_track
    WHERE utid IN (
        SELECT utid FROM thread
        WHERE is_main_thread = 1
    )
)
ORDER BY dur DESC
LIMIT 20;

-- CPU frequency distribution during the trace
SELECT
    cpu,
    CAST(value AS INT) as freq_khz,
    COUNT(*) as sample_count,
    SUM(dur) / 1e9 as total_seconds
FROM counter
JOIN counter_track ON counter.track_id = counter_track.id
WHERE counter_track.name = 'cpufreq'
GROUP BY cpu, freq_khz
ORDER BY cpu, freq_khz;

-- Scheduling latency for a specific process
SELECT
    thread.name,
    AVG(sched_slice.dur) / 1e6 as avg_runtime_ms,
    MAX(sched_slice.dur) / 1e6 as max_runtime_ms,
    COUNT(*) as schedule_count
FROM sched_slice
JOIN thread USING (utid)
JOIN process USING (upid)
WHERE process.name LIKE '%myapp%'
GROUP BY thread.name
ORDER BY avg_runtime_ms DESC;

-- Binder transaction latency
SELECT
    client_ts,
    client_dur / 1e6 as dur_ms,
    client_process,
    server_process
FROM android_binder_txns
WHERE client_dur > 16e6  -- longer than one frame
ORDER BY client_dur DESC
LIMIT 20;
```

Using `trace_processor_shell` interactively:

```bash
# Launch interactive SQL shell
trace_processor_shell trace.perfetto-trace

# Run a query file
trace_processor_shell --query-file=analysis.sql trace.perfetto-trace
```

### 58.3.7 Perfetto UI

The Perfetto UI (at `ui.perfetto.dev`) provides a web-based visualization:

```mermaid
graph LR
    subgraph "Browser"
        UI["Perfetto UI"]
        WASM["TraceProcessor<br/>(WASM)"]
        VIZ["Timeline Visualization"]
        SQL["SQL Console"]
    end

    subgraph "Input"
        FILE["Trace file"]
        ADB["adb WebUSB"]
        URL["URL"]
    end

    FILE --> UI
    ADB --> UI
    URL --> UI

    UI --> WASM
    WASM --> VIZ
    WASM --> SQL
```

Key UI features:

- **Timeline view**: Scroll/zoom through trace events organized by process
  and thread.

- **SQL console**: Run ad-hoc queries against the trace.
- **Metrics**: Pre-built metric queries for common analysis tasks (startup time,
  jank, memory, etc.).

- **Flamegraph**: For CPU profiling and heap profiling data.
- **Flow events**: Visualize causal relationships (e.g., binder
  request->response).

### 58.3.8 Perfetto Trace Format

Perfetto traces use a protobuf-based format defined in
`external/perfetto/protos/perfetto/trace/trace.proto`.  The trace is a
sequence of `TracePacket` messages:

```mermaid
graph TD
    subgraph "Trace File Structure"
        TRACE["Trace (repeated TracePacket)"]
        TP1["TracePacket #1<br/>(clock snapshot)"]
        TP2["TracePacket #2<br/>(process_tree)"]
        TP3["TracePacket #3<br/>(ftrace_events)"]
        TP4["TracePacket #4<br/>(track_event)"]
        TPN["TracePacket #N<br/>(...)"]
    end

    TRACE --> TP1
    TRACE --> TP2
    TRACE --> TP3
    TRACE --> TP4
    TRACE --> TPN
```

Key protobuf types in the trace format:

| Proto file | Contents |
|------------|----------|
| `trace.proto` | Top-level Trace message |
| `trace_packet.proto` | TracePacket with all possible data source payloads |
| `ftrace/ftrace_event_bundle.proto` | Ftrace event data |
| `track_event/track_event.proto` | User-space trace events |
| `ps/process_tree.proto` | Process/thread metadata |
| `clock_snapshot.proto` | Clock synchronization data |
| `profiling/profile_packet.proto` | CPU/heap profile data |
| `android/packages_list.proto` | Android package metadata |
| `android/recovered_trace_info.proto` | Post-reboot trace recovery metadata |
| `power/battery_counters.proto` | Battery counter data |

In Android 17 QPR2, AOSP updates Perfetto to the `v58.2`/`v58.3` release line
(`external/perfetto/CHANGELOG`).  `TracePacket` adds field `138`
(`recovered_trace_info`) to record the raw file size and truncated byte count
after an unexpected reboot.  `ObfuscatedClass.MergedClasses` in
`profiling/deobfuscation.proto` (`:63-68`) adds the schema for R8 merged-class
metadata.  `ProguardParser` (`deobfuscator.cc:466`) parses
`com.android.tools.r8.mergedClasses` JSON comments, and
`MakeDeobfuscationPackets()` (`deobfuscator.cc:545-572,616`) serializes them
into `DeobfuscationMapping` packets.  However,
`DeobfuscationTracker::DeobfuscateHeapGraph()` (`deobfuscation_tracker.cc:322-416`)
does not yet consume `merged_classes` for heap dumps.

Three read-only performance flags in `external/perfetto/perfetto_flags.aconfig:31-58`
are also enabled in `cp3a`:

- **`sys_stats_large_read`**: `SysStatsDataSource::ReadFile()`
  (`sys_stats_data_source.cc:794-820`) loops `read()` until EOF instead of
  issuing a single `pread()`.
- **`use_pcre2`**: `regex.cc:42-43` selects `RegexPcre2` instead of
  `std::regex` when PCRE2 support is built.
- **`use_unix_socket_inotify`**: `WatchUnixSocketCreation()`
  (`unix_socket.cc:1338-1352`) uses `inotify` on linked Unix sockets so clients
  reconnect immediately after `traced` restarts.

The trace processor imports all these packet types and builds a relational
database from them, which is then queryable via SQL.

### 58.3.9 Perfetto Metrics

Perfetto ships with pre-built metrics.  Each metric can run on a trace and
needs no SQL:

```bash
# Compute a specific metric
trace_processor_shell --run-metrics android_startup \
    trace.perfetto-trace

# Compute several Android metrics at once, as JSON
trace_processor_shell --run-metrics android_mem,android_startup,\
android_binder,android_blocking_calls_cuj_metric \
    --metrics-output=json trace.perfetto-trace
```

Available Android-specific metrics:

| Metric | Description |
|--------|-------------|
| `android_startup` | App cold/warm/hot startup time breakdown |
| `android_binder` | Binder transaction latency statistics |
| `android_mem` | Memory usage over time |
| `android_blocking_calls_cuj_metric` | Calls that block the main thread during CUJs |
| `android_camera` | Camera pipeline latency |
| `android_cpu` | CPU usage and scheduling metrics |
| `android_gpu` | GPU utilization metrics |
| `android_jank_cuj` | Frame jank detection and classification |
| `android_lmk` | Low memory killer events |
| `android_ion` | ION/DMA-BUF memory allocation |

### 58.3.10 Common Perfetto Recipes

**Record a system trace from the command line:**

```bash
# Quick 10-second trace with common categories
adb shell perfetto -o /data/misc/perfetto-traces/trace \
    -t 10s \
    sched freq idle am wm gfx view input

# Record with custom config file
adb shell perfetto -c - --txt < config.pbtxt \
    -o /data/misc/perfetto-traces/trace
```

**Record a long trace to file with circular buffer:**

```bash
adb shell perfetto \
    --txt \
    -c - \
    -o /data/misc/perfetto-traces/trace <<EOF
buffers { size_kb: 262144  fill_policy: RING_BUFFER }
data_sources {
    config {
        name: "linux.ftrace"
        ftrace_config {
            ftrace_events: "sched/sched_switch"
            atrace_categories: "gfx"
            atrace_categories: "view"
        }
    }
}
duration_ms: 60000
EOF
```

**Record app startup:**

```bash
# Start trace, launch app, stop trace
adb shell perfetto --background \
    -o /data/misc/perfetto-traces/startup_trace \
    -t 15s sched freq am wm gfx view dalvik

adb shell am start -W com.example.myapp/.MainActivity
sleep 15
adb pull /data/misc/perfetto-traces/startup_trace .
```

---

## 58.4 simpleperf: CPU Profiling

### 58.4.1 Architecture

simpleperf is Android's native CPU profiler, built on top of the Linux
`perf_events` subsystem.  Its source lives in `system/extras/simpleperf/`.

```mermaid
graph TB
    subgraph "simpleperf Architecture"
        subgraph "Record Phase (on device)"
            CMD_RECORD["cmd_record.cpp"]
            EVT_SEL["EventSelectionSet"]
            EVT_FD["EventFd<br/>(perf_event_open)"]
            MMAP["mmap'd ring buffer"]
            UNWINDER["OfflineUnwinder"]
            REC_FILE["perf.data file"]
        end

        subgraph "Report Phase (host or device)"
            CMD_REPORT["cmd_report.cpp"]
            CMD_STAT["cmd_stat.cpp"]
            DSO["DSO symbol resolution"]
            CALLCHAIN["CallChainJoiner"]
            FLAME["FlameGraph generation"]
        end

        subgraph "Kernel"
            PE["perf_event subsystem"]
            PMU["PMU counters"]
            SW_EVT["Software events"]
            TP_EVT["Tracepoint events"]
        end
    end

    CMD_RECORD --> EVT_SEL
    EVT_SEL --> EVT_FD
    EVT_FD --> PE
    PE --> PMU
    PE --> SW_EVT
    PE --> TP_EVT
    EVT_FD --> MMAP
    MMAP --> UNWINDER
    UNWINDER --> REC_FILE

    REC_FILE --> CMD_REPORT
    REC_FILE --> CMD_STAT
    CMD_REPORT --> DSO
    CMD_REPORT --> CALLCHAIN
    CALLCHAIN --> FLAME
```

### 58.4.2 The Command Framework

simpleperf uses a modular command framework defined in
`system/extras/simpleperf/command.h`:

```cpp
// system/extras/simpleperf/command.h
class Command {
 public:
  Command(const std::string& name, const std::string& short_help_string,
          const std::string& long_help_string);
  virtual bool Run(const std::vector<std::string>&) { return false; }
  // ...
};

// Registered commands:
void RegisterRecordCommand();
void RegisterReportCommand();
void RegisterStatCommand();
void RegisterListCommand();
void RegisterKmemCommand();
void RegisterTraceSchedCommand();
void RegisterMonitorCommand();
// ... and more
```

The main commands:

| Command | Source | Purpose |
|---------|--------|---------|
| `record` | `cmd_record.cpp` | Collect profiling samples |
| `report` | `cmd_report.cpp` | Analyze recorded data |
| `stat` | `cmd_stat.cpp` | Count hardware events |
| `list` | `cmd_list.cpp` | List available events |
| `dumprecord` | `cmd_dumprecord.cpp` | Dump raw record content |
| `inject` | `cmd_inject.cpp` | Process ETM data |
| `kmem` | `cmd_kmem.cpp` | Kernel memory profiling |
| `trace-sched` | `cmd_trace_sched.cpp` | Scheduling trace analysis |
| `monitor` | `cmd_monitor.cpp` | Real-time event monitoring |

### 58.4.3 EventFd: The perf_event Interface

The `EventFd` class (`system/extras/simpleperf/event_fd.h`) wraps the
kernel's `perf_event_open()` system call:

```cpp
// system/extras/simpleperf/event_fd.h
class EventFd {
 public:
  static std::unique_ptr<EventFd> OpenEventFile(
      const perf_event_attr& attr, pid_t tid, int cpu,
      EventFd* group_event_fd, const std::string& event_name,
      bool report_error = true);

  bool SetEnableEvent(bool enable);
  bool ReadCounter(PerfCounter* counter);
  bool CreateMappedBuffer(size_t mmap_pages, bool report_error);
  std::vector<char> GetAvailableMmapData();
  bool CreateAuxBuffer(size_t aux_buffer_size, bool report_error);
  bool StartPolling(IOEventLoop& loop,
                    const std::function<bool()>& callback);

 protected:
  const perf_event_attr attr_;
  int perf_event_fd_;
  volatile perf_event_mmap_page* mmap_metadata_page_;
  char* mmap_data_buffer_;
  size_t mmap_data_buffer_size_;
};
```

The `PerfCounter` structure captures counter values with time-enabled and
time-running fields for multiplexing:

```cpp
struct PerfCounter {
  uint64_t value;         // The event count
  uint64_t time_enabled;  // Time the counter was enabled
  uint64_t time_running;  // Time the counter was actually running
  uint64_t id;            // Counter ID for group identification
};
```

### 58.4.4 Recording CPU Profiles

**Basic CPU profiling:**

```bash
# Profile a running process
adb shell simpleperf record -p <pid> --duration 10 -o /data/local/tmp/perf.data

# Profile a command
adb shell simpleperf record -o /data/local/tmp/perf.data -- ls /

# Profile with dwarf-based call graphs
adb shell simpleperf record -p <pid> --call-graph dwarf \
    --duration 10 -o /data/local/tmp/perf.data

# Profile with frame-pointer call graphs (faster, less accurate)
adb shell simpleperf record -p <pid> --call-graph fp \
    --duration 10 -o /data/local/tmp/perf.data

# Profile system-wide (requires root)
adb shell simpleperf record -a --duration 10 -o /data/local/tmp/perf.data
```

**Profiling a specific app:**

```bash
# Profile a debuggable/profileable app
adb shell simpleperf record --app com.example.myapp \
    --call-graph dwarf --duration 10 \
    -o /data/local/tmp/perf.data
```

### 58.4.5 Analyzing Results

**Text-based report:**

```bash
# Pull the data
adb pull /data/local/tmp/perf.data .

# Basic report
simpleperf report -i perf.data

# Sort by different criteria
simpleperf report -i perf.data --sort comm,pid,tid,dso,symbol

# Show call graph
simpleperf report -i perf.data -g

# Filter by DSO
simpleperf report -i perf.data --dsos /system/lib64/libc.so
```

**Sample report output:**

```
Overhead  Shared Object            Symbol
62.23%    libmyapp.so              MyApp::processFrame()
 15.42%   libc.so                  memcpy
  8.17%   libart.so                art::gc::Heap::ConcurrentCopying
  5.33%   libhwui.so               android::uirenderer::RenderNode::pr...
  3.89%   [kernel.kallsyms]        copy_page
  2.11%   libutils.so              android::RefBase::incStrong
  ...
```

### 58.4.6 Flame Graphs

simpleperf includes scripts to generate flame graphs:

```bash
# Generate flame graph HTML
python simpleperf/scripts/report_html.py -i perf.data -o report.html

# Generate Brendan Gregg-style flame graph
# (the inferno entry point is the inferno.sh / inferno.bat wrapper, which
#  invokes system/extras/simpleperf/scripts/inferno/inferno.py)
simpleperf/scripts/inferno.sh -i perf.data -o flame.html

# Generate FlameGraph-compatible folded stacks
python3 simpleperf/scripts/stackcollapse.py -i perf.data > stacks.txt
```

```mermaid
graph TB
    subgraph "Flame Graph Reading Guide"
        direction TB
        A["Width = % of total samples"]
        B["Vertical = call depth (caller below, callee above)"]
        C["Color = arbitrary (no special meaning)"]
        D["Horizontal order = alphabetical (not temporal)"]
    end

    subgraph "Example Stack"
        MAIN["main() ---- 100%"]
        PROC["processFrame() ---- 60%"]
        RENDER["renderScene() ---- 35%"]
        MEMCPY["memcpy() ---- 15%"]
        GC["GC::collect() ---- 8%"]
    end

    MAIN --> PROC
    MAIN --> GC
    PROC --> RENDER
    PROC --> MEMCPY
```

### 58.4.7 Hardware Performance Counters

simpleperf can count specific hardware events:

```bash
# Count cache misses
adb shell simpleperf stat -e cache-misses,cache-references \
    -p <pid> --duration 5

# Count branch mispredictions
adb shell simpleperf stat \
    -e branch-misses,branch-instructions \
    -p <pid> --duration 5

# Count instructions per cycle (IPC)
adb shell simpleperf stat \
    -e instructions,cpu-cycles \
    -p <pid> --duration 5

# List all available events
adb shell simpleperf list
```

**Sample stat output:**

```
Performance counter statistics:

    523,847,293  cpu-cycles          # 1.523 GHz
    312,567,891  instructions        # 0.60 insn per cycle
     12,345,678  cache-references
      1,234,567  cache-misses        # 10.00% of all cache refs
         56,789  branch-misses       # 0.18% of all branches

       0.344123  seconds time elapsed
```

### 58.4.8 ETM (Embedded Trace Macrocell) Support

simpleperf supports ARM's ETM for instruction-level tracing, exposed through
files like `ETMDecoder.h`, `ETMRecorder.h`, and `ETMConstants.h`:

```bash
# Record ETM trace
adb shell simpleperf record -e cs-etm --duration 1 \
    -p <pid> -o /data/local/tmp/etm.data

# Inject and process ETM data
simpleperf inject -i etm.data -o etm_processed.data

# Analyze branch coverage
simpleperf inject -i etm.data --output branch-list \
    -o branch_list.txt
```

### 58.4.9 simpleperf Scripts

simpleperf includes a rich set of Python scripts in
`system/extras/simpleperf/scripts/` for common workflows:

| Script | Purpose |
|--------|---------|
| `app_profiler.py` | Automated app profiling with symbol resolution |
| `report_html.py` | Generate interactive HTML report with flame chart |
| `inferno.sh` / `inferno/inferno.py` | Generate standalone flame graph HTML |
| `report_sample.py` | Convert perf.data to protocol buffer format |
| `annotate.py` | Source-level annotation of hot functions |
| `pprof_proto_generator.py` | Generate pprof format for Go ecosystem |
| `simpleperf_report_lib.py` | Python library for custom analysis scripts |
| `binary_cache_builder.py` | Build a cache of binaries for symbolization |
| `debug_unwind_reporter.py` | Debug unwinding issues |

Example workflow using `app_profiler.py`:

```bash
# This script handles the entire record-pull-symbolize workflow
python3 app_profiler.py \
    -p com.example.myapp \
    -r "-g --duration 10" \
    -lib path/to/app/native/libs/

# Then generate an HTML report
python3 report_html.py -i perf.data -o report.html
```

### 58.4.10 Call Graph Methods Comparison

simpleperf supports two methods for capturing call stacks (`--call-graph
fp` and `--call-graph dwarf`); with neither, it records flat samples only.
(LBR-style hardware branch recording is an x86 perf feature that simpleperf
does not implement.)

```mermaid
graph TD
    subgraph "DWARF-based (--call-graph dwarf)"
        D1["Most accurate"]
        D2["Works with all compilers"]
        D3["Higher overhead (stack copy)"]
        D4["Larger perf.data files"]
    end

    subgraph "Frame Pointer (--call-graph fp)"
        F1["Lower overhead"]
        F2["Requires -fno-omit-frame-pointer"]
        F3["Not always available in release builds"]
        F4["Smaller perf.data files"]
    end
```

| Method | Flag | Accuracy | Overhead | Stack Depth |
|--------|------|----------|----------|-------------|
| DWARF | `--call-graph dwarf` | Excellent | Medium-High | Unlimited |
| Frame Pointer | `--call-graph fp` | Good | Low | Unlimited (if FP set) |
| None | (default) | Flat only | Minimal | 0 |

### 58.4.11 JIT Debug Support

simpleperf handles JIT-compiled code (from ART) through the
`JITDebugReader` class (`system/extras/simpleperf/JITDebugReader.h`).  This
class reads the JIT debug descriptor from the ART runtime to resolve symbols
in JIT-compiled methods.

```mermaid
sequenceDiagram
    participant SP as simpleperf
    participant ART as ART Runtime
    participant Kernel as Kernel

    SP->>Kernel: perf_event_open()
    Kernel-->>SP: fd

    Note over ART: JIT compiles method M

    ART->>ART: Update jit_debug_descriptor
    SP->>ART: Read /proc/<pid>/mem<br/>(JIT debug descriptor)
    SP->>SP: Map JIT code range to<br/>method name + offset

    Kernel->>SP: Sample event (IP in JIT region)
    SP->>SP: Resolve to "com.example.App.method()"
```

### 58.4.12 Profcollect Background Fleet Profiling

`profcollectd` (`system/extras/profcollectd/`) runs periodic `simpleperf` ETM and
kernel sampling in the background and packages reports for fleet analysis.
`RELEASE_ALLOW_PROFCOLLECT_IN_USER`
(`build/release/flag_declarations/RELEASE_ALLOW_PROFCOLLECT_IN_USER.textproto:1-8`,
`true` in `cp4a`) permits `profcollectd` and `profcollectctl` on allowlisted user
builds. `ProfcollectForwardingService.shouldStartService()`
(`frameworks/base/services/profcollect/src/com/android/server/profcollect/ProfcollectForwardingService.java:233-246`)
still requires `Build.IS_DEBUGGABLE` or explicit opt-in via
`Settings.Global.USAGE_AND_DIAGNOSTICS_ENABLED`.

When `enable_profcollect_service_uploader`
(`frameworks/base/services/profcollect/flags.aconfig:4-9`, enabled in
`trunk_staging`) is active, `ProfcollectForwardingService` upgrades both
recovery and upload (`ProfcollectForwardingService.java:524,576,627-628`):

1. **Native reconnect**: `createAndUploadReport()` calls
   `tryConnectNativeService()` if the `IProfCollectd` binder handle is null.
2. **Bound upload HAL**: `uploadReportViaService()` verifies platform
   signature match on `config_profcollectUploaderServicePackage`, binds
   `android.os.action.DEBUG_FILE_UPLOAD`, and obtains `@VintfStability`
   `IDebugFileUploadService`
   (`frameworks/hardware/interfaces/debugfileupload/aidl/android/frameworks/debugfileupload/IDebugFileUploadService.aidl:32-43`).
3. **Pipe streaming**: It calls `uploader.upload("PROFCOLLECT_PROFILE", readFd, uuidBytes)`
   and streams the `.zip` report through a `ParcelFileDescriptor` pipe on a
   dedicated `profcollect-streamer` thread. If the binding is missing or null, it
   falls back to the legacy `com.android.shell.action.PROFCOLLECT_UPLOAD`
   broadcast.

---

## 58.5 heapprofd: Heap Profiling via Perfetto

### 58.5.1 Architecture

heapprofd is a native heap profiler that integrates with Perfetto for
collection and visualization.  Its source is in
`external/perfetto/src/profiling/memory/`.

```mermaid
graph TB
    subgraph "Target Process"
        MALLOC["malloc() / free()"]
        INTERCEPT["heapprofd client<br/>(LD_PRELOAD or signal)"]
        SHM["Shared memory<br/>ring buffer"]
    end

    subgraph "heapprofd Daemon"
        PRODUCER["HeapprofdProducer"]
        BOOKKEEP["Bookkeeping<br/>(call stacks, sizes)"]
        UNWINDER_H["Stack unwinding"]
    end

    subgraph "Perfetto"
        TRACED_H["traced"]
        OUTPUT["Trace file (.perfetto-trace)"]
    end

    subgraph "Analysis"
        TP_H["trace_processor"]
        FLAMEGRAPH["Heap flamegraph"]
    end

    MALLOC --> INTERCEPT
    INTERCEPT --> SHM
    SHM --> PRODUCER
    PRODUCER --> BOOKKEEP
    PRODUCER --> UNWINDER_H
    PRODUCER --> TRACED_H
    TRACED_H --> OUTPUT
    OUTPUT --> TP_H
    TP_H --> FLAMEGRAPH
```

### 58.5.2 Key Source Files

| File | Purpose |
|------|---------|
| `heapprofd.cc` | Daemon entry point |
| `heapprofd_producer.cc` | Perfetto producer integration |
| `client.cc` | In-process client library |
| `client_api.cc` | Public API for custom allocators |
| `bookkeeping.cc` | Call-stack deduplication and size tracking |
| `bookkeeping_dump.cc` | Serialization of profile data |

### 58.5.3 How It Works

1. **Interception**: heapprofd intercepts `malloc`/`free` calls either via
   `LD_PRELOAD` (for debuggable apps) or via a signal-based mechanism that
   patches the malloc dispatch table at runtime.

2. **Sampling**: Not every allocation is recorded.  heapprofd uses Poisson
   sampling: the probability that an allocation is sampled is proportional
   to its size.  The sampling interval is configurable (default: 4096
   bytes).

3. **Stack unwinding**: When an allocation is sampled, the client captures
   the stack (with frame pointers or DWARF).  Then it sends the stack to the
   daemon via shared memory.

4. **Bookkeeping**: The daemon deduplicates call stacks and tracks cumulative
   allocation sizes.  This gives a compact representation.

5. **Output**: Profile data flows into Perfetto's trace format, viewable in
   the Perfetto UI as a flamegraph.

### 58.5.4 Using heapprofd

**Via Perfetto config:**

```protobuf
# heap_profile.pbtxt
buffers { size_kb: 131072 }
data_sources {
    config {
        name: "android.heapprofd"
        heapprofd_config {
            sampling_interval_bytes: 4096
            process_cmdline: "com.example.myapp"
            continuous_dump_config {
                dump_phase_ms: 0
                dump_interval_ms: 5000
            }
            shmem_size_bytes: 8388608
            block_client: true
        }
    }
}
duration_ms: 30000
```

```bash
# Record heap profile
adb shell perfetto -c /data/local/tmp/heap_profile.pbtxt \
    -o /data/misc/perfetto-traces/heap.perfetto-trace

# Or use the convenience script
python3 external/perfetto/tools/heap_profile \
    -n com.example.myapp \
    -d 30 \
    --sampling-interval 4096
```

**Via Android Studio**: The Memory Profiler in Android Studio can trigger
native heap dumps that use heapprofd under the hood.

### 58.5.5 Analysis with trace_processor

```sql
-- Find the allocation sites with the most bytes
-- (allocations reference a callsite, whose leaf frame carries the symbol)
SELECT
    SUM(hpa.size) as total_bytes,
    COUNT(*) as alloc_count,
    spf.name as leaf_frame
FROM heap_profile_allocation hpa
JOIN stack_profile_callsite spc ON hpa.callsite_id = spc.id
JOIN stack_profile_frame spf ON spc.frame_id = spf.id
GROUP BY hpa.callsite_id
ORDER BY total_bytes DESC
LIMIT 20;

-- Track allocations over time
SELECT
    ts / 1e9 as time_s,
    SUM(size) as cumulative_bytes
FROM heap_profile_allocation
WHERE size > 0
GROUP BY CAST(ts / 1e9 AS INT)
ORDER BY time_s;
```

### 58.5.6 Java Heap Profiling

For Java heap analysis, use `am dumpheap`:

```bash
# Dump Java heap for analysis
adb shell am dumpheap <pid> /data/local/tmp/heap.hprof

# Pull and analyze with Android Studio or MAT
adb pull /data/local/tmp/heap.hprof .
```

Java heap dumps capture:

- All live objects with their fields
- GC roots and reference chains
- Class metadata and instance counts
- Retained size calculations

---

## 58.6 dumpsys: Service Inspection

### 58.6.1 Architecture

`dumpsys` is Android's universal service diagnostic tool.  It connects to
every registered Binder service and invokes their `dump()` method.

The implementation is in `frameworks/native/cmds/dumpsys/`:

```mermaid
graph TB
    subgraph "dumpsys (frameworks/native/cmds/dumpsys/)"
        MAIN_DS["main.cpp"]
        DUMPSYS_CLASS["Dumpsys class<br/>(dumpsys.h / dumpsys.cpp)"]
    end

    subgraph "Binder Infrastructure"
        SM["ServiceManager"]
        BINDER["Binder IPC"]
        PRIO["PriorityDumper"]
    end

    subgraph "System Services"
        AMS_D["ActivityManagerService"]
        WMS_D["WindowManagerService"]
        PM_D["PackageManagerService"]
        SF_D["SurfaceFlinger"]
        BT_D["BluetoothService"]
        NET_D["ConnectivityService"]
        BAT_D["BatteryStatsService"]
        OTHER["... 100+ more services"]
    end

    MAIN_DS --> DUMPSYS_CLASS
    DUMPSYS_CLASS --> SM
    SM --> BINDER
    BINDER --> AMS_D
    BINDER --> WMS_D
    BINDER --> PM_D
    BINDER --> SF_D
    BINDER --> BT_D
    BINDER --> NET_D
    BINDER --> BAT_D
    BINDER --> OTHER
```

### 58.6.2 The Dumpsys Class

The `Dumpsys` class (`frameworks/native/cmds/dumpsys/dumpsys.h`) orchestrates
service enumeration and dump collection:

```cpp
// frameworks/native/cmds/dumpsys/dumpsys.h
class Dumpsys {
  public:
    explicit Dumpsys(android::IServiceManager* sm) : sm_(sm) {}

    int main(int argc, char* const argv[]);

    Vector<String16> listServices(int priorityFlags,
                                   bool supportsProto) const;

    static void setServiceArgs(Vector<String16>& args, bool asProto,
                               int priorityFlags);

    enum Type {
        TYPE_DUMP = 0x1,
        TYPE_PID = 0x2,
        TYPE_STABILITY = 0x4,
        TYPE_THREAD = 0x8,
        TYPE_CLIENTS = 0x10,
    };

    status_t startDumpThread(int dumpTypeFlags,
                              const String16& serviceName,
                              const Vector<String16>& args);
    status_t writeDump(int fd, const String16& serviceName,
                       std::chrono::milliseconds timeout,
                       bool asProto, ...);
    void stopDumpThread(bool dumpComplete);
};
```

### 58.6.3 Dump Execution Flow

When you run `dumpsys <service>`, the following sequence occurs:

```mermaid
sequenceDiagram
    participant User as adb shell
    participant DS as dumpsys
    participant SM as ServiceManager
    participant SVC as Target Service

    User->>DS: dumpsys activity
    DS->>SM: checkService("activity")
    SM-->>DS: IBinder reference

    DS->>DS: pipe() for output redirect
    DS->>DS: Start dump thread

    Note over DS: Dump thread runs in parallel with timeout monitoring

    DS->>SVC: service->dump(fd, args)

    alt Dump completes
        SVC-->>DS: dump output via fd
        DS->>DS: poll() reads data
        DS-->>User: Output to stdout
    else Timeout (default 10s)
        DS-->>User: "DUMP TIMEOUT EXPIRED"
        DS->>DS: Detach thread
    end
```

The thread-based execution with timeout protection is critical -- a hung
service cannot block the entire dumpsys process.  The default timeout is
10 seconds, configurable with `-t`:

```cpp
// frameworks/native/cmds/dumpsys/dumpsys.cpp
int timeoutArgMs = 10000;  // default 10 seconds
```

### 58.6.4 Priority-Based Dumping

Services register with dump priority levels, and dumpsys can filter by
priority:

```cpp
// From dumpsys.cpp
static bool ConvertPriorityTypeToBitmask(const String16& type,
                                          int& bitmask) {
    if (type == PriorityDumper::PRIORITY_ARG_CRITICAL) {
        bitmask = IServiceManager::DUMP_FLAG_PRIORITY_CRITICAL;
        return true;
    }
    if (type == PriorityDumper::PRIORITY_ARG_HIGH) {
        bitmask = IServiceManager::DUMP_FLAG_PRIORITY_HIGH;
        return true;
    }
    if (type == PriorityDumper::PRIORITY_ARG_NORMAL) {
        bitmask = IServiceManager::DUMP_FLAG_PRIORITY_NORMAL;
        return true;
    }
    return false;
}
```

Usage:

```bash
# Dump only critical-priority services
adb shell dumpsys --priority CRITICAL

# Dump only high-priority services
adb shell dumpsys --priority HIGH

# Dump only normal-priority services
adb shell dumpsys --priority NORMAL
```

### 58.6.5 Additional Dump Types

Beyond the standard `dump()` call, dumpsys supports several alternative
information queries:

```bash
# Show PID of the service host process
adb shell dumpsys --pid activity

# Show Binder stability information
adb shell dumpsys --stability activity

# Show thread usage
adb shell dumpsys --thread activity

# Show client PIDs
adb shell dumpsys --clients activity
```

These are implemented as separate dump type flags:

```cpp
// From dumpsys.cpp - startDumpThread()
if (dumpTypeFlags & TYPE_PID) {
    status_t err = dumpPidToFd(service, remote_end, ...);
}
if (dumpTypeFlags & TYPE_STABILITY) {
    status_t err = dumpStabilityToFd(service, remote_end);
}
if (dumpTypeFlags & TYPE_THREAD) {
    status_t err = dumpThreadsToFd(service, remote_end);
}
if (dumpTypeFlags & TYPE_CLIENTS) {
    status_t err = dumpClientsToFd(service, remote_end);
}
if (dumpTypeFlags & TYPE_DUMP) {
    status_t err = service->dump(remote_end.get(), args);
}
```

### 58.6.6 Essential dumpsys Commands Reference

This is a comprehensive reference of the most useful dumpsys commands for
each major subsystem:

**Activity Manager:**

```bash
# Full activity manager state
adb shell dumpsys activity

# Currently running activities
adb shell dumpsys activity activities

# Running services
adb shell dumpsys activity services

# Broadcast receivers
adb shell dumpsys activity broadcasts

# Content providers
adb shell dumpsys activity providers

# Recent tasks
adb shell dumpsys activity recents

# Process states
adb shell dumpsys activity processes

# Intent resolution
adb shell dumpsys activity intents

# OOM adjustment levels
adb shell dumpsys activity oom

# Specific package info
adb shell dumpsys activity package com.example.myapp

# Memory info for a process
adb shell dumpsys meminfo <pid_or_package>
```

**Window Manager:**

```bash
# Full window manager state
adb shell dumpsys window

# Window hierarchy
adb shell dumpsys window windows

# Display information
adb shell dumpsys window displays

# Input method state
adb shell dumpsys window input

# Policy state
adb shell dumpsys window policy

# Animator state
adb shell dumpsys window animator

# Tokens
adb shell dumpsys window tokens

# Visible apps
adb shell dumpsys window visible-apps
```

**Package Manager:**

```bash
# Full package manager dump
adb shell dumpsys package

# List all packages
adb shell dumpsys package packages

# Specific package
adb shell dumpsys package com.example.myapp

# Permission state
adb shell dumpsys package permissions

# Preferred activities
adb shell dumpsys package preferred-xml

# Shared users
adb shell dumpsys package shared-users

# Features
adb shell dumpsys package features
```

**SurfaceFlinger (Graphics):**

```bash
# Full SurfaceFlinger state
adb shell dumpsys SurfaceFlinger

# Layer hierarchy
adb shell dumpsys SurfaceFlinger --list

# Display state
adb shell dumpsys SurfaceFlinger --displays

# Display identification data (EDID blob)
adb shell dumpsys SurfaceFlinger --display-id

# Frame statistics
adb shell dumpsys SurfaceFlinger --latency <window_name>

# Frame-timing statistics (TimeStats)
adb shell dumpsys SurfaceFlinger --timestats
```

**Battery and Power:**

```bash
# Battery statistics
adb shell dumpsys batterystats

# Battery stats for a package
adb shell dumpsys batterystats <package>

# Reset battery stats
adb shell dumpsys batterystats --reset

# Power manager state
adb shell dumpsys power

# Device idle (Doze) state
adb shell dumpsys deviceidle

# CPU info
adb shell dumpsys cpuinfo
```

**Networking:**

```bash
# Network stats
adb shell dumpsys netstats

# Connectivity state
adb shell dumpsys connectivity

# Wi-Fi state
adb shell dumpsys wifi

# Telephony state
adb shell dumpsys telephony.registry
```

**Media:**

```bash
# Audio state
adb shell dumpsys audio

# Media session state
adb shell dumpsys media_session

# Camera state
adb shell dumpsys media.camera
```

**Miscellaneous:**

```bash
# Input system state
adb shell dumpsys input

# Notification state
adb shell dumpsys notification

# Alarm manager
adb shell dumpsys alarm

# Job scheduler
adb shell dumpsys jobscheduler

# Sensor service
adb shell dumpsys sensorservice

# USB state
adb shell dumpsys usb

# Account information
adb shell dumpsys account

# List all services
adb shell dumpsys -l

# Proto format output (for machine parsing)
adb shell dumpsys --proto <service>
```

### 58.6.7 dumpsys Command-Line Reference

```
Usage: dumpsys
         To dump all services.
or:
       dumpsys [-t TIMEOUT] [--priority LEVEL] [--clients] [--dump]
               [--pid] [--thread]
               [--help | -l | --skip SERVICES | SERVICE [ARGS]]

Options:
  --help           Show help
  -l               Only list services, do not dump them
  -t TIMEOUT_SEC   Timeout in seconds (default 10)
  -T TIMEOUT_MS    Timeout in milliseconds (default 10000)
  --clients        Dump client PIDs instead of usual dump
  --dump           Ask the service to dump itself (default)
  --pid            Dump PID instead of usual dump
  --proto          Filter services that support proto dumps
  --priority LEVEL Filter by priority (CRITICAL|HIGH|NORMAL)
  --skip SERVICES  Dump all except listed services (comma-separated)
  --stability      Dump binder stability information
  --thread         Dump thread usage
```

---

## 58.7 Winscope: Window and Surface Tracing

### 58.7.1 Overview

Winscope is a web-based tool for inspecting window and surface state.  It
captures snapshots from WindowManagerService and SurfaceFlinger to visualize
the entire window hierarchy at any point in time.

The source lives in `development/tools/winscope/`.

```mermaid
graph TB
    subgraph "On Device"
        WMS_W["WindowManagerService"]
        SF_W["SurfaceFlinger"]
        TRANS["Transactions trace"]
        LAYERS["Layers trace"]
        WM_TRACE["WM trace"]
        INPUT_W["InputManager trace"]
    end

    subgraph "Collection"
        ADB_W["adb shell"]
        PROXY["winscope_proxy.py"]
    end

    subgraph "Winscope Web App"
        UPLOAD["Trace upload"]
        TIMELINE["Timeline view"]
        HIERARCHY["Window hierarchy"]
        SURFACE["Surface visualization"]
        PROPERTIES["Property inspector"]
    end

    WMS_W --> WM_TRACE
    SF_W --> LAYERS
    SF_W --> TRANS

    ADB_W --> WM_TRACE
    ADB_W --> LAYERS
    ADB_W --> TRANS

    PROXY --> WM_TRACE
    PROXY --> LAYERS

    WM_TRACE --> UPLOAD
    LAYERS --> UPLOAD
    TRANS --> UPLOAD
    INPUT_W --> UPLOAD

    UPLOAD --> TIMELINE
    UPLOAD --> HIERARCHY
    UPLOAD --> SURFACE
    UPLOAD --> PROPERTIES
```

### 58.7.2 Capturing Traces

**SurfaceFlinger traces:**

The old binder-code trigger (`service call SurfaceFlinger 1025`) is
deprecated and now returns `NAME_NOT_FOUND`.  Layer traces are captured
through Perfetto as the `android.surfaceflinger.layers` data source:

```bash
# Record a SurfaceFlinger layer trace via Perfetto
adb shell perfetto -o /data/misc/perfetto-traces/layers.perfetto-trace -c - <<EOF
buffers { size_kb: 63488 }
data_sources {
  config {
    name: "android.surfaceflinger.layers"
  }
}
duration_ms: 10000
EOF
adb pull /data/misc/perfetto-traces/layers.perfetto-trace .

# Transaction traces still use binder code 1041
adb shell su root service call SurfaceFlinger 1041 i32 1   # start
adb shell su root service call SurfaceFlinger 1041 i32 0   # stop
adb pull /data/misc/wmtrace/transactions_trace.winscope .
```

**WindowManager traces:**

`adb shell wm tracing start/stop` is likewise rejected on current builds
("Shell commands are ignored. Any type of action should be performed
through perfetto."); WindowManager tracing is the `android.windowmanager`
Perfetto data source:

```bash
# Record a WindowManager trace via Perfetto
adb shell perfetto -o /data/misc/perfetto-traces/wm.perfetto-trace -c - <<EOF
buffers { size_kb: 63488 }
data_sources {
  config {
    name: "android.windowmanager"
  }
}
duration_ms: 10000
EOF
adb pull /data/misc/perfetto-traces/wm.perfetto-trace .
```

**Using the Winscope proxy (recommended):**

```bash
# Start the proxy
python3 development/tools/winscope/src/adb/winscope_proxy.py

# Open Winscope in browser
# Navigate to winscope.googleplex.com or a local build
# Connect to the proxy for direct device interaction
```

Winscope also extracts its trace configuration logic into a headless TypeScript
core package (`development/tools/winscope/src/trace_collection/core/`).  It
exposes `PerfettoConfigBuilder` and `populateDefaultDataSourceConfig()` for
the browser collector and downstream CLI trace collectors.  Its
`UiTraceTarget.CUJ` preset captures ftrace, atrace, process stats, and frame
timeline data for Jank CUJ tracing.

**ProtoLog and IME tracing flags (`cp4a`)**:

- **`java_native_protolog`**: `frameworks/base/core/java/android/tracing/flags.aconfig:25-30`
  (enabled in `cp4a`) routes `PerfettoProtoLogImpl`
  (`PerfettoProtoLogImpl.java:239-277,472-505`) through `ProtoLogNative` JNI
  instead of registering a Java Perfetto `DataSource` directly.
- **`perfetto_ime_fine_grained_config`**: `android/tracing/flags.aconfig:39-44`
  (enabled in `cp4a`) lets `InputMethodDataSource`
  (`InputMethodDataSource.java:90-99`) and `ImeTracingPerfettoImpl`
  (`ImeTracingPerfettoImpl.java:87-162`) toggle `client`, `service`, and
  `manager_service` dumps independently per tracing session.

### 58.7.3 Winscope Features

Winscope provides several analysis views:

| View | Purpose |
|------|---------|
| **Timeline** | Scrub through time, see state changes |
| **Window hierarchy** | Tree view of all windows, tasks, activities |
| **Layer hierarchy** | SurfaceFlinger layer tree with properties |
| **Surface visualization** | 2D/3D rendering of visible surfaces |
| **Transitions** | Shell transition animations |
| **Jank CUJs** | Critical User Journey latency and CUJ tag inspection (`ViewerJankCujs`) |
| **Properties** | Detailed properties for selected item |
| **Input** | Input event dispatch visualization |

For large traces, `TraceProcessorFactory.initHttpRpcEngine()`
(`development/tools/winscope/src/trace_processor/trace_processor_factory.ts`)
connects via `HttpRpcEngine` over WebSocket to an external `trace_processor`
daemon alongside the default WASM engine.  Winscope also defines an
**Assistant** plugin contract
(`development/tools/winscope/src/app/plugins/assistant_interface.ts:128-153`)
with `AssistantInterface`, `ConversationHistoryItem`, and
`ASSISTANT_SERVICE_TOKEN`.  That token defaults to `null`, so concrete
assistant implementations live downstream of AOSP.  Android 17 QPR2 removes the
legacy `abt_chrome_extension` fallback because Winscope fetches attachments
directly via Issue Tracker parameters.

### 58.7.4 Common Winscope Use Cases

1. **Window overlap debugging**: Identify unexpected windows in the Z-order
   that may be obscuring content.

2. **Transition animation issues**: Step through shell transitions
   frame-by-frame to find animation glitches.

3. **Surface leak detection**: Look for surfaces that remain allocated after
   their owning activity is destroyed.

4. **IME (keyboard) layout issues**: Inspect the window stack when the soft
   keyboard is visible to debug resize/pan behavior.

5. **Multi-display debugging**: Examine window placement across multiple
   logical displays.

### 58.7.5 Interpreting Winscope Data

When analyzing Winscope traces, focus on these key properties:

**Window properties to inspect:**

| Property | What to check |
|----------|--------------|
| `mIsVisible` | Is the window actually visible? |
| `mSurfaceControl` | Does it have a valid surface? |
| `mFrame` | Position and size on screen |
| `mFlags` | Window flags (FLAG_NOT_TOUCHABLE, FLAG_SECURE, etc.) |
| `mInputChannel` | Is input dispatched to this window? |
| `mAnimating` | Is the window mid-animation? |
| `mTaskId` | Which task owns this window? |

**SurfaceFlinger layer properties to inspect:**

| Property | What to check |
|----------|--------------|
| `z` | Z-order in the layer tree |
| `bounds` | Visible bounds |
| `color.alpha` | Transparency |
| `bufferTransform` | Rotation/flip applied |
| `compositionType` | Client vs. device composition |
| `isOpaque` | Can layers behind be skipped? |
| `damage` | Dirty region for this frame |

### 58.7.6 Debugging Window Focus Issues

A common Winscope use case is debugging focus-related problems:

```mermaid
flowchart TD
    A["User reports input goes to wrong window"]
    A --> B["Capture WM trace during reproduce"]
    B --> C["Open in Winscope"]
    C --> D["Find the timestamp of the misbehavior"]
    D --> E["Check which window has input focus"]
    E --> F{"Expected window has focus?"}
    F -- No --> G["Check window visibility and z-order"]
    G --> H["Check FLAG_NOT_FOCUSABLE<br/>and FLAG_NOT_TOUCHABLE"]
    F -- Yes --> I["Check InputDispatcher state<br/>via dumpsys input"]
```

---

## 58.8 bugreport and bugreportz

### 58.8.1 Architecture

A bugreport is a comprehensive snapshot of device state, implemented by the
`dumpstate` service (`frameworks/native/cmds/dumpstate/`).  It aggregates
logs, system properties, service dumps, and diagnostic commands into a single
ZIP file.

```mermaid
graph TB
    subgraph "Trigger"
        ADB_BR["adb bugreport"]
        UI["Settings > Bug report"]
        API["BugreportManager API"]
    end

    subgraph "dumpstate (frameworks/native/cmds/dumpstate/)"
        DS_MAIN["dumpstate.cpp"]
        DS_UTIL["DumpstateUtil"]
        POOL["DumpPool (parallel)"]
        TASK["TaskQueue"]
        PROGRESS["Progress tracking"]
    end

    subgraph "Data Sources"
        LOGCAT_BR["logcat (all buffers)"]
        DUMPSYS_BR["dumpsys (all services)"]
        PROCS["Process state (/proc)"]
        PROPS["System properties"]
        TOMBSTONES_BR["Recent tombstones"]
        KERNEL_BR["Kernel logs (dmesg)"]
        ANR["ANR traces"]
        NETWORK["Network diagnostics"]
        STORAGE["Storage statistics"]
        HAL["HAL dumps (IDumpstateDevice)"]
    end

    subgraph "Output"
        ZIP["bugreport-{device}-{date}.zip"]
        TEXT["main text dump"]
        PROTO_BR["Protobuf sections"]
        SCREENSHOTS["Screenshot(s)"]
    end

    ADB_BR --> DS_MAIN
    UI --> DS_MAIN
    API --> DS_MAIN

    DS_MAIN --> POOL
    POOL --> LOGCAT_BR
    POOL --> DUMPSYS_BR
    POOL --> PROCS
    POOL --> PROPS
    POOL --> TOMBSTONES_BR
    POOL --> KERNEL_BR
    POOL --> ANR
    POOL --> NETWORK
    POOL --> STORAGE
    POOL --> HAL

    DS_MAIN --> TASK
    TASK --> ZIP
    ZIP --> TEXT
    ZIP --> PROTO_BR
    ZIP --> SCREENSHOTS
```

### 58.8.2 bugreport vs bugreportz

| Tool | Source | Output | Use case |
|------|--------|--------|----------|
| `bugreport` | `frameworks/native/cmds/bugreport/bugreport.cpp` | Deprecation warning only | Stub -- prints a redirect to `bugreportz` |
| `bugreportz` | `frameworks/native/cmds/bugreportz/bugreportz.cpp` | Zip file path | Modern, comprehensive |
| `adb bugreport` | adb client | Downloads zip | Recommended method |

The modern workflow:

```bash
# Recommended: adb bugreport automatically uses bugreportz
adb bugreport ./bugreport.zip

# Generates: bugreport-<device>-<date>.zip
```

### 58.8.3 Bugreport Contents

A typical bugreport ZIP contains:

```
bugreport-device-2024-01-15-14-30-00.zip
  |-- bugreport-device-2024-01-15-14-30-00.txt   (main dump)
  |-- version.txt                                 (format version)
  |-- dumpstate_board.bin                         (HAL binary data)
  |-- proto/
  |     |-- battery_stats.proto
  |     |-- window_manager.proto
  |     |-- ...
  |-- lshal-debug/
  |     |-- android.hardware.graphics.composer@2.4
  |     |-- ...
  |-- screenshot.png
```

The main text dump includes (in order):

1. System build information
2. Uptime and date
3. System properties
4. Process and thread listings
5. **logcat** output (main, system, crash, events, radio buffers)
6. **dumpsys** output for every service
7. Kernel log (dmesg)
8. Recent tombstones
9. ANR traces
10. File system state
11. Network diagnostics
12. Battery statistics
13. Memory information
14. Disk usage

### 58.8.4 Progress Tracking

The `Progress` class in `dumpstate.h` provides real-time progress reporting
to the UI or adb:

```cpp
// frameworks/native/cmds/dumpstate/dumpstate.h
class Progress {
  public:
    static const int kDefaultMax;  // empirical estimate
    explicit Progress(const std::string& path = "");
    // ...
};

class DurationReporter {
  public:
    explicit DurationReporter(const std::string& title,
                              bool logcat_only = false,
                              bool verbose = false,
                              int duration_fd = STDOUT_FILENO);
    ~DurationReporter();
  private:
    std::string title_;
    uint64_t started_;
};
```

### 58.8.5 dumpstate Internals

The `Dumpstate` class in `frameworks/native/cmds/dumpstate/dumpstate.h`
orchestrates the entire bugreport collection.  Key architectural features:

**Parallel collection with DumpPool**: Modern dumpstate uses a thread pool
(`DumpPool`) to collect independent sections in parallel, significantly
reducing total bugreport generation time:

```mermaid
graph TB
    subgraph "DumpPool (parallel execution)"
        T1["Thread 1:<br/>logcat main"]
        T2["Thread 2:<br/>logcat system"]
        T3["Thread 3:<br/>dumpsys activity"]
        T4["Thread 4:<br/>dmesg"]
        T5["Thread 5:<br/>procfs reads"]
    end

    subgraph "TaskQueue (ordered assembly)"
        Q1["Section: Build info"]
        Q2["Section: System props"]
        Q3["Section: Logcat (main)"]
        Q4["Section: Logcat (system)"]
        Q5["Section: Dumpsys"]
        QN["Section: Kernel log"]
    end

    subgraph "Output"
        ZIP_O["bugreport.zip"]
    end

    T1 --> Q3
    T2 --> Q4
    T3 --> Q5
    T4 --> QN
    T5 --> Q2

    Q1 --> ZIP_O
    Q2 --> ZIP_O
    Q3 --> ZIP_O
    Q4 --> ZIP_O
    Q5 --> ZIP_O
    QN --> ZIP_O
```

**HAL integration**: `dumpstate` calls into the vendor AIDL HAL defined at
`hardware/interfaces/dumpstate/aidl/android/hardware/dumpstate/IDumpstateDevice.aidl:21-138`
to include hardware-specific diagnostic data. `GetDumpstateBoardAidlService()`
(`frameworks/native/cmds/dumpstate/dumpstate.cpp:2581-2592`) looks up
`android.hardware.dumpstate.IDumpstateDevice/default`, and `DoDumpstateBoardAidl()`
(`lines 2537-2579`) invokes `dumpstateBoard()` with a 45-second timeout and
restarts the HAL via `ctl.interface_restart` if it hangs.

`dumpstateBoard()` (`IDumpstateDevice.aidl:28-71,110`) accepts a text FD
(`dumpstate_board.txt`) and an optional binary FD (`dumpstate_board.bin`). Its
`DumpstateMode` parameter scopes output to `FULL`, `INTERACTIVE`, `REMOTE`,
`WEAR`, `CONNECTIVITY`, `WIFI`, `DEFAULT`, or `PROTO` (`0` through `7`).
`CONNECTIVITY` (`4`) omits app package names and user traffic, while `PROTO` (`7`)
writes a vendor-defined protobuf to the first FD. It throws
`ERROR_UNSUPPORTED_MODE` (`1`) or `ERROR_DEVICE_LOGGING_NOT_ENABLED` (`2`) when
a mode or logging policy rejects the dump. The HAL also exposes
`getVerboseLoggingEnabled()` and `setVerboseLoggingEnabled()`
(`IDumpstateDevice.aidl:121-137`), backed in the default implementation by
`persist.dumpstate.verbose_logging.enabled`
(`hardware/interfaces/dumpstate/aidl/default/Dumpstate.cpp:30,72-84`). Disabling
verbose logging restricts dumps to non-identifying essentials.

```cpp
// Simplified from dumpstate.cpp
void Dumpstate::DumpstateBoard(int out_fd) {
    // Looks up "android.hardware.dumpstate.IDumpstateDevice/default"
    // via the service manager and wraps it with
    // IDumpstateDevice::fromBinder(...)
    auto dumpstate_hal = GetDumpstateBoardAidlService();
    if (dumpstate_hal != nullptr) {
        // ... open the dumpstate_board.txt/.bin output fds ...
        dumpstate_hal->dumpstateBoard(dumpstate_fds, dumpstate_hal_mode,
                                      timeout_sec);
    }
}
```

**Duration tracking**: Every section is timed with `DurationReporter`,
providing insight into which sections are slow and may need optimization:

```cpp
class DurationReporter {
  public:
    explicit DurationReporter(const std::string& title, ...);
    ~DurationReporter();  // Logs elapsed time on destruction
  private:
    std::string title_;
    uint64_t started_;
};
```

### 58.8.6 Analyzing Bugreports

**Manual analysis:**

```bash
# Unzip
unzip bugreport-*.zip

# Search for crashes
grep -n "FATAL EXCEPTION" bugreport-*.txt

# Search for ANRs
grep -n "ANR in" bugreport-*.txt

# Find tombstones
grep -n "Tombstone" bugreport-*.txt

# Check battery drain
grep -n "Battery Stats" bugreport-*.txt
```

**Using Battery Historian:**

```bash
# Upload bugreport to Battery Historian web interface
# https://bathist.ef.lc/ (or self-hosted)

# Or run locally:
docker run -p 9999:9999 gcr.io/battery-historian/stable
# Upload zip to http://localhost:9999
```

---

## 58.9 Tombstones and debuggerd

### 58.9.1 Architecture Overview

When a native process crashes, Android's `debuggerd` infrastructure captures
a tombstone -- a detailed crash dump including registers, backtrace, memory
maps, and open files.  This is implemented in `system/core/debuggerd/`.

```mermaid
graph TB
    subgraph "Crash Flow"
        direction TB
        CRASH["Process receives fatal signal<br/>(SIGSEGV, SIGABRT, etc.)"]
        HANDLER["debuggerd_handler.cpp<br/>(signal handler)"]
        PSEUDO["Pseudothread<br/>(clone'd thread)"]
        CRASH_DUMP["crash_dump<br/>(crash_dump.cpp)"]
        TOMBSTONED_D["tombstoned<br/>(tombstoned.cpp)"]
        TOMBSTONE_FILE["Tombstone file<br/>(/data/tombstones/)"]
        AM_NOTIFY["ActivityManager<br/>notification"]
    end

    CRASH --> HANDLER
    HANDLER --> PSEUDO
    PSEUDO --> CRASH_DUMP
    CRASH_DUMP --> TOMBSTONED_D
    TOMBSTONED_D --> TOMBSTONE_FILE
    CRASH_DUMP --> AM_NOTIFY
```

### 58.9.2 The Signal Handler: debuggerd_handler

Every native process has a signal handler registered by
`system/core/debuggerd/handler/debuggerd_handler.cpp`.  This handler
catches fatal signals and spawns the `crash_dump` process:

```cpp
// system/core/debuggerd/handler/debuggerd_handler.cpp
#define CRASH_DUMP_NAME "crash_dump64"  // or crash_dump32
#define CRASH_DUMP_PATH "/apex/com.android.runtime/bin/" CRASH_DUMP_NAME
```

The handler follows strict safety rules:

- It runs in signal context, so it cannot use malloc, locks, or most libc
  functions.

- It uses `clone()` to create a "pseudothread" that can safely call
  `execle()` to spawn `crash_dump`.

- It communicates crash info (registers, siginfo, ucontext) via a pipe.

### 58.9.3 The CrashInfo Protocol

The handler sends crash information to `crash_dump` through a pipe, using
the `CrashInfo` structure from `system/core/debuggerd/protocol.h`:

```cpp
// system/core/debuggerd/protocol.h
struct CrashInfoDataCommon {
  uint32_t version;
  siginfo_t siginfo;
  ucontext_t ucontext;
  uintptr_t abort_msg_address;
};

struct CrashInfoDataDynamic {
  uintptr_t fdsan_table_address;
  uintptr_t gwp_asan_state;
  uintptr_t gwp_asan_metadata;
  uintptr_t scudo_stack_depot;
  uintptr_t scudo_region_info;
  uintptr_t scudo_ring_buffer;
  size_t scudo_ring_buffer_size;
  size_t scudo_stack_depot_size;
  bool recoverable_crash;
  uintptr_t crash_detail_page;
};

struct CrashInfo {
  CrashInfoDataCommon c;
  CrashInfoDataDynamic d;
};
```

The dynamic section includes addresses for:

- **fdsan table**: File descriptor sanitizer state
- **GWP-ASan**: Sampling-based memory error detection state
- **Scudo**: Heap allocator metadata for detecting use-after-free and buffer
  overflows

### 58.9.4 crash_dump: The Data Collector

`crash_dump` (`system/core/debuggerd/crash_dump.cpp`) is the main workhorse.
Its operation follows this sequence:

```mermaid
sequenceDiagram
    participant Handler as Signal Handler
    participant PT as Pseudothread
    participant CD as crash_dump
    participant Kernel as Kernel
    participant TS as tombstoned
    participant AM as ActivityManager

    Handler->>PT: clone()
    PT->>CD: execle("crash_dump64")

    Note over CD: ParseArgs(target_tid, pseudothread_tid, dump_type)

    CD->>CD: alarm(30s) -- timeout safety

    loop For each thread
        CD->>Kernel: PTRACE_SEIZE(tid)
        CD->>Kernel: PTRACE_INTERRUPT(tid)
        CD->>Kernel: Read registers
        CD->>CD: Read thread name, SELinux label
    end

    CD->>PT: Signal to fork VM process
    PT->>Kernel: clone() -> vm_pid
    CD->>Kernel: PTRACE_DETACH(all threads)

    Note over CD: drop_capabilities()

    CD->>TS: connect_tombstone_server()
    TS-->>CD: output_fd, proto_fd

    alt Backtrace mode
        CD->>CD: dump_backtrace()
    else Tombstone mode
        CD->>CD: engrave_tombstone()
    end

    CD->>AM: activity_manager_notify()
    CD->>TS: notify_completion()
```

Key code points from `crash_dump.cpp`:

1. **Thread enumeration**: Uses `GetProcessTids()` from procinfo to find all
   threads.

2. **Register reading**: Uses `ptrace(PTRACE_SEIZE)` and
   `PTRACE_INTERRUPT` to stop threads and read registers without disturbing
   the process more than necessary.

3. **VM process snapshot**: Forks a copy of the target process's address
   space, allowing crash_dump to read memory even after threads resume.

4. **Guest architecture support**: For processes running under NativeBridge
   (e.g., ARM on x86), `ReadGuestRegisters()` extracts the translated
   architecture's register state from TLS.

5. **Stack unwinding**: Uses `unwindstack::AndroidRemoteUnwinder` to produce
   backtraces from the VM process snapshot.

### 58.9.5 tombstoned: The Storage Manager

`tombstoned` (`system/core/debuggerd/tombstoned/tombstoned.cpp`) manages
tombstone file storage and intercept registration:

```cpp
// tombstoned.cpp (simplified)
class CrashQueue {
 public:
  CrashQueue(const std::string& dir_path,
             const std::string& file_name_prefix,
             size_t max_artifacts,
             size_t max_concurrent_dumps,
             bool supports_proto,
             bool world_readable);
  // ...
};
```

tombstoned maintains separate queues for:

- **Native crashes**: Stored as `tombstone_XX` in `/data/tombstones/`
- **Java traces**: Stored for ANR analysis
- **Intercepts**: Registered by debuggers that want to receive crash data
  instead of writing to disk

The communication uses three named sockets:

```cpp
// system/core/debuggerd/protocol.h
constexpr char kTombstonedCrashSocketName[] = "tombstoned_crash";
constexpr char kTombstonedJavaTraceSocketName[] = "tombstoned_java_trace";
constexpr char kTombstonedInterceptSocketName[] = "tombstoned_intercept";
```

### 58.9.6 Tombstone Format

A tombstone file contains multiple sections:

```
*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***
Build fingerprint: 'google/crosshatch/crosshatch:14/AP1A.12345/...'
Revision: 'MP1.0'
ABI: 'arm64'
Timestamp: 2024-01-15 14:30:00.123456789+0000
Process uptime: 523s
Cmdline: /system/bin/myservice
pid: 12345, ppid: 1, tid: 12345, name: myservice  >>> /system/bin/myservice <<<
uid: 1000
tagged_addr_ctrl: 0x0000000000000001 (PR_TAGGED_ADDR_ENABLE)
signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), fault addr 0x0000000000000000
    x0  0x0000007b4c123450  x1  0x0000000000000000  x2  0x0000000000000010
    x3  0x0000007b4c123460  x4  0x0000000000000001  x5  0x0000000000000000
    ...
    sp  0x0000007fc8765400  lr  0x0000007b4c001234  pc  0x0000007b4c005678

backtrace:
      #00 pc 0000000000005678  /system/lib64/libmyservice.so (MyFunc+24)
      #01 pc 0000000000001234  /system/lib64/libmyservice.so (main+56)
      #02 pc 00000000000abcde  /apex/com.android.runtime/lib64/bionic/libc.so
                               (__libc_init+100)

stack:
         0000007fc8765380  0000000000000000
         0000007fc8765388  0000007b4c123450  /system/lib64/libmyservice.so
         ...

memory near x0 ([anon:scudo:primary]):
    0000007b4c123440 6f6c6c6548 726f5720 0021646c 00000000  HelloWorld!.....
    ...

open files:
    fd 0: /dev/null (unowned)
    fd 1: /dev/null (unowned)
    fd 2: /dev/null (unowned)
    fd 3: socket:[12345] (unowned)
    fd 4: /data/myservice/cache.db (owned by FILE* 0x7b4c200100)
    ...

memory map (165 entries):
    ...
    0000007b4c000000-0000007b4c010000 r-xp  /system/lib64/libmyservice.so
    0000007b4c010000-0000007b4c011000 r--p  /system/lib64/libmyservice.so
    0000007b4c011000-0000007b4c012000 rw-p  /system/lib64/libmyservice.so
    ...
```

### 58.9.7 Protobuf Tombstones

Modern tombstones are also written in protobuf format, defined in
`system/core/debuggerd/proto/tombstone.proto`.  The protobuf format is
machine-parseable and can be converted to text.  The top-level `Tombstone`
message carries the crashing process identity (`pid`, `tid`, `uid`).  It also
carries the parent process id (`ppid`, field 29).  Field 29 was added so triage
tooling can attribute a crash to its launcher or zygote without re-reading
`/proc`.

The message also carries the signal info, register sets, threads,
memory mappings, and the GWP-ASan/Scudo "cause" records.  It can be rendered to
the classic text layout shown above:

```bash
# View proto tombstone as text
adb shell pbtombstone /data/tombstones/tombstone_00.pb

# Or pull and process locally
adb pull /data/tombstones/tombstone_00.pb
```

### 58.9.8 Reading and Analyzing Tombstones

**Finding tombstones:**

```bash
# List recent tombstones
adb shell ls -la /data/tombstones/

# Read a tombstone
adb shell cat /data/tombstones/tombstone_00

# Pull all tombstones
adb pull /data/tombstones/ ./tombstones/
```

**Analysis workflow:**

```mermaid
flowchart TD
    A["Read tombstone"] --> B["Identify signal and fault address"]
    B --> C{"Signal type?"}

    C -- "SIGSEGV (11)" --> D["NULL deref? Check fault addr"]
    D -- "addr == 0x0" --> D1["Null pointer dereference"]
    D -- "addr in code range" --> D2["Code corruption / bad jump"]
    D -- "addr near stack" --> D3["Stack overflow"]
    D -- "other" --> D4["Use-after-free / wild pointer"]

    C -- "SIGABRT (6)" --> E["Check abort message"]
    E --> E1["Look for FORTIFY, fdsan,<br/>assertion failure messages"]

    C -- "SIGBUS (7)" --> F["Alignment / mapping error"]

    B --> G["Read backtrace"]
    G --> H["Identify crashing function"]
    H --> I["Cross-reference with source code"]

    B --> J["Check memory map"]
    J --> K["Verify fault address is<br/>mapped/unmapped"]

    B --> L["Check GWP-ASan / Scudo info"]
    L --> M["Memory error details<br/>(use-after-free, overflow)"]
```

**Symbolizing tombstones:**

```bash
# Use ndk-stack for symbolization
adb logcat | ndk-stack -sym path/to/symbols/

# Or use addr2line directly
aarch64-linux-android-addr2line -f -e libmyservice.so 0x5678
```

### 58.9.9 Using debuggerd Manually

The `debuggerd` command can be used to trigger dumps of running processes:

```bash
# Generate a tombstone for a running process
adb shell debuggerd <pid>

# Generate just a backtrace
adb shell debuggerd -b <pid>

# Generate Java traces
adb shell debuggerd -j <pid>
```

When a process hangs in uninterruptible sleep (`D` state) or zombie (`Z` state)
instead of crashing, `debuggerd <pid>` can stall on kernel state. In those
kernel live-lock cases, `llkd` (`system/core/llkd/`, Chapter 12, Section 12.13)
polls `/proc` via `llkCheck()` (`system/core/llkd/libllkd.cpp:955-1270`). It
kills the stalled process (`llkKillOneProcess()`, `lines 460-493`) or panics
the kernel with a SysRq dump if it stays unkillable.

### 58.9.10 ActivityManager Notification

When a fatal crash occurs, `crash_dump` notifies ActivityManager through a
local socket:

```cpp
// crash_dump.cpp
static bool activity_manager_notify(pid_t pid, int signal,
    const std::string& amfd_data, bool recoverable_crash) {
    unique_fd amfd(socket_local_client(
        "/data/system/ndebugsocket",
        ANDROID_SOCKET_NAMESPACE_FILESYSTEM, SOCK_STREAM));

    // Protocol: pid (32-bit), signal (32-bit), recoverable (byte), dump text
    uint32_t datum = htonl(pid);
    WriteFully(amfd, &datum, sizeof(datum));
    datum = htonl(signal);
    WriteFully(amfd, &datum, sizeof(datum));
    uint8_t recoverable_byte = recoverable_crash ? 1 : 0;
    WriteFully(amfd, &recoverable_byte, sizeof(recoverable_byte));
    WriteFully(amfd, amfd_data.c_str(), amfd_data.size() + 1);
    // ...
}
```

This notification triggers the familiar "app has stopped" dialog and allows
ActivityManager to decide whether to restart the process.

### 58.9.11 libdebuggerd: Tombstone Generation

The actual tombstone content is generated by `libdebuggerd`
(`system/core/debuggerd/libdebuggerd/`), which contains the logic for
formatting crash dumps:

| File | Purpose |
|------|---------|
| `tombstone.cpp` | Text-format tombstone generation |
| `tombstone_proto.cpp` | Protobuf-format tombstone generation |
| `tombstone_proto_to_text.cpp` | Proto-to-text conversion |
| `backtrace.cpp` | Backtrace-only dumps (for `debuggerd -b`) |
| `utility.cpp` | Shared utilities (memory dumps, register formatting) |
| `gwp_asan.cpp` | GWP-ASan crash analysis |
| `scudo.cpp` | Scudo allocator crash analysis |
| `open_files_list.cpp` | Open file descriptor enumeration |

The tombstone generation flow:

```mermaid
flowchart TD
    A["engrave_tombstone()"] --> B["Write header<br/>(build, ABI, timestamp)"]
    B --> C["Write signal info<br/>(signal number, fault address)"]
    C --> D["Write registers"]
    D --> E["Write backtrace<br/>(using AndroidRemoteUnwinder)"]
    E --> F["Write stack memory dump"]
    F --> G["Write memory near registers"]
    G --> H{"GWP-ASan state available?"}
    H -- Yes --> I["Write GWP-ASan report<br/>(allocation/deallocation stacks)"]
    H -- No --> J{"Scudo metadata available?"}
    J -- Yes --> K["Write Scudo report<br/>(heap corruption details)"]
    J -- No --> L["Write open files list"]
    I --> L
    K --> L
    L --> M["Write memory map"]
    M --> N["Write other thread backtraces"]
    N --> O["Write log tail"]
```

### 58.9.12 GWP-ASan Integration

GWP-ASan (a sampling-based memory error detector) integrates with debuggerd
to provide detailed crash information for memory errors.  When GWP-ASan
detects an error, the tombstone includes:

- The allocation backtrace (where the memory was allocated)
- The deallocation backtrace (where it was freed, for use-after-free)
- The error type (use-after-free, buffer-overflow, buffer-underflow,
  double-free)

- The exact offset of the access relative to the allocation

```
Cause: [GWP-ASan]: Use After Free, 0 bytes into a 64-byte
    allocation at 0x7b4c123450

Allocated by thread 12345:
      #00 pc 0x1234  /system/lib64/libc.so (malloc+16)
      #01 pc 0x5678  /system/lib64/libmyservice.so (create_buffer+24)
      #02 pc 0x9abc  /system/lib64/libmyservice.so (init+80)

Deallocated by thread 12345:
      #00 pc 0x1240  /system/lib64/libc.so (free+16)
      #01 pc 0x5700  /system/lib64/libmyservice.so (destroy_buffer+24)
      #02 pc 0x9b00  /system/lib64/libmyservice.so (cleanup+64)
```

### 58.9.13 Scudo Allocator Integration

Scudo (Android's hardened memory allocator) also reports detailed information
in tombstones when it detects heap corruption:

- Chunk header corruption
- Invalid free (freeing non-allocated memory)
- Double free
- Buffer overflow detected via quarantine

### 58.9.14 Crash Detail Pages

The `crash_detail_page` field in `CrashInfoDataDynamic` allows processes to
register custom crash detail strings that will be included in the tombstone.
This is useful for applications to provide context about what they were doing
when the crash occurred.

### 58.9.15 wait_for_debugger

For interactive debugging of native crashes, set the system property
`debug.debuggerd.wait_for_debugger` to `true`.  When a crash occurs,
crash_dump will send SIGSTOP to the crashing process and print a message:

```
***********************************************************

* Process 12345 has been suspended while crashing.
* To attach the debugger, run this on the host:
*

*     lldbclient.py -p 12345
*
***********************************************************
```

### 58.9.16 libunwindstack: Shared Native, JIT, and DEX Unwinding

`libunwindstack` (`system/unwinding/libunwindstack/`) is Android's shared stack
unwinding library across crash, profiling, and runtime tools. It supports
ARM, ARM64, RISC-V 64, x86, and x86_64 (`README.md:23-32`). Callers enter
through two main API layers (`include/unwindstack/AndroidUnwinder.h:58-178`,
`include/unwindstack/Unwinder.h:56-167`):

- **`AndroidLocalUnwinder`** (`AndroidUnwinder.h:133-159`,
  `AndroidUnwinder.cpp:107-235`): Unwinds the current process using
  `LocalUpdatableMaps` (`Maps.h:112-131`, `Maps.cpp:141-267`) and
  `Memory::CreateProcessMemoryThreadCached(getpid())`. For the calling thread,
  it reads registers via `RegsGetLocal()`; for sibling threads, `ThreadUnwinder`
  signals the thread with `BIONIC_SIGNAL_BACKTRACE` (`SIGRTMIN` on host).

- **`AndroidRemoteUnwinder`** (`AndroidUnwinder.h:161-178`,
  `AndroidUnwinder.cpp:237-271`): Unwinds another process by PID using
  `RemoteMaps` (`Maps.h:95-104`) and `Regs::RemoteGetArch()`.

- **ELF, DWARF, DEX, and JIT frames** (`Unwinder.cpp:53-303`,
  `JitDebug.cpp:38-41`, `DexFiles.cpp:38-41`): `Unwinder::Unwind()` resolves
  each PC to a `MapInfo` and `Elf` object. It steps DWARF
  `.eh_frame`/`.debug_frame` (up to DWARF 4 and minimal DWARF 5) or ARM `.exidx`
  tables. `AndroidUnwinder::Initialize()` (`AndroidUnwinder.cpp:77-98`) locates
  `__jit_debug_descriptor` and `__dex_debug_descriptor` inside `libart.so` or
  `libartd.so`. This lets `JitDebug` unwind JIT code and
  `Unwinder::FillInDexFrame()` inject virtual ART interpreter frames from
  `regs_->dex_pc()`.

- **Map and ELF caching** (`Elf.h:119-151`, `Elf.cpp:355-397`,
  `MapInfo.cpp:330-485`, `MemoryCache.h:33-91`): Enabling
  `Elf::SetCachingEnabled(true)` caches parsed `Elf` instances by map name and
  `elf_start_offset`. `MapInfo::InheritElfObject()` shares one `Elf` across
  split read-only and executable `lld` segments. `MemoryCache` and
  `MemoryThreadCache` cache reads up to 64 bytes, and
  `LocalUpdatableMaps::ReparseLocked()` refreshes mappings incrementally under a
  `std::shared_mutex`.

Five major platform subsystems build on `libunwindstack`:

- **`debuggerd` and `tombstoned`**: `crash_dump`
  (`system/core/debuggerd/crash_dump.cpp:828-866`) runs `AndroidRemoteUnwinder`
  against the forked `vm_pid` memory snapshot, including translated NativeBridge
  guest architectures.
- **`simpleperf`**: `OfflineUnwinderImpl::UnwindCallChain()`
  (`system/extras/simpleperf/OfflineUnwinder.cpp:284-338`) feeds recorded
  stack buffers (`Memory::CreateOfflineMemory()`) and `MAPS_FLAGS_JIT_SYMFILE_MAP`
  mappings into `Unwinder`.
- **`heapprofd`**: Perfetto's heap unwinder
  (`external/perfetto/src/profiling/memory/unwinding.cc:121-179`) combines
  `Unwinder`, `StackOverlayMemory`, `JitDebug`, and `DexFiles`. Chapter 8
  (Sections 8.7.3 and 8.7.11) covers `heapprofd` and `libprocinfo`
  `/proc/<pid>/maps` parsing in detail.
- **ART**: The runtime uses `AndroidLocalUnwinder` for thread dumps
  (`art/runtime/native_stack_dump.cc:323`, `art/runtime/thread_list.cc:131`),
  `Unwinder` with `Elf::SetCachingEnabled(true)` (`art/runtime/backtrace_helper.cc:55-83`),
  and `AndroidRemoteUnwinder` in `art/tools/signal_dumper/signal_dumper.cc:502,593`.
- **`init`**: `InitFatalReboot()` (`system/core/init/reboot_utils.cpp:163-170`)
  invokes `AndroidLocalUnwinder` to log a backtrace before rebooting on a fatal
  signal (Chapter 4).

---

## 58.10 Android Studio Profiler Integration

### 58.10.1 Architecture

Android Studio's Profiler provides a GUI for the same underlying tools
discussed above.  It communicates with on-device agents through `adb forward`.

```mermaid
graph TB
    subgraph "Android Studio"
        CPU_PROF["CPU Profiler"]
        MEM_PROF["Memory Profiler"]
        NET_PROF["Network Profiler"]
        ENERGY["Energy Profiler"]
        LAYOUT["Layout Inspector"]
        DB_INSP["Database Inspector"]
    end

    subgraph "Transport Layer"
        ADB_PROF["adb forward"]
        JDWP["JDWP Agent"]
        PERFD["perfd (legacy)"]
        PERF_AGENT["profiler agent"]
    end

    subgraph "On-Device Tools"
        SIMPRF_AS["simpleperf"]
        HEAPPROFD_AS["heapprofd"]
        PERFETTO_AS["Perfetto"]
        ART_PROF["ART profiling"]
        NETWORK_AGENT["Network agent"]
    end

    CPU_PROF --> ADB_PROF
    MEM_PROF --> ADB_PROF
    NET_PROF --> ADB_PROF
    ENERGY --> ADB_PROF

    ADB_PROF --> JDWP
    ADB_PROF --> PERF_AGENT

    PERF_AGENT --> SIMPRF_AS
    PERF_AGENT --> HEAPPROFD_AS
    PERF_AGENT --> PERFETTO_AS
    JDWP --> ART_PROF
    PERF_AGENT --> NETWORK_AGENT

    LAYOUT --> ADB_PROF
    DB_INSP --> ADB_PROF
```

### 58.10.2 CPU Profiler Modes

| Mode | Implementation | Output |
|------|---------------|--------|
| **Sample Java Methods** | ART sampling profiler | Method trace |
| **Trace Java Methods** | ART method tracing (full instrumentation) | Method trace |
| **Sample C/C++ Functions** | simpleperf | Flame chart |
| **Trace System Calls** | Perfetto (atrace) | System trace |

### 58.10.3 How CPU Profiling Works

**Java method sampling** uses the ART runtime's built-in sampling profiler,
which periodically records the Java call stack without instrumenting every
method entry/exit.

**Native sampling** uses simpleperf under the hood:

1. Android Studio configures simpleperf with the appropriate PID and
   sampling rate.

2. simpleperf collects samples using `perf_event_open()`.
3. Samples are streamed back to the host via the transport agent.
4. Android Studio renders the flame chart in the UI.

**System trace** uses Perfetto:

1. A `TraceConfig` is generated based on the user's selections.
2. `perfetto` records system-wide events.
3. The trace file is pulled and loaded into Android Studio's trace viewer,
   which shares code with the Perfetto UI.

### 58.10.4 Memory Profiler Modes

| Mode | Implementation | What it shows |
|------|---------------|--------------|
| **Java heap dump** | `Debug.dumpHprofData()` | All live Java objects |
| **Native heap dump** | heapprofd | Native allocations with stacks |
| **Allocation tracking** | ART allocation callbacks | Per-object allocation site |
| **Leak detection** | hprof + leak canary logic | Likely leaked activities/fragments |

### 58.10.5 Profileable vs Debuggable

For profiling release builds:

```xml
<!-- AndroidManifest.xml -->
<application ...>
    <profileable android:shell="true" />
    <!-- ... -->
</application>
```

This allows simpleperf and heapprofd to attach without requiring
`debuggable=true`, which would disable compiler optimizations and give
misleading performance data.

| Attribute | CPU Profile | Heap Profile | Java Debug | Perf Impact |
|-----------|-------------|-------------|------------|-------------|
| `debuggable=true` | Yes | Yes | Yes | Significant |
| `profileable=true` | Yes | Yes | No | Minimal |
| Neither | No | No | No | None |

---

## 58.11 GPU Debugging

### 58.11.1 Overview

GPU debugging on Android requires specialized tools because GPU operations
are asynchronous and occur on separate hardware.

```mermaid
graph TB
    subgraph "Application"
        GL["OpenGL ES / Vulkan"]
    end

    subgraph "GPU Debugging Tools"
        RENDERDOC["RenderDoc"]
        GAPID["GAPID (AGI)"]
        LAYERS["Vulkan Validation Layers"]
        GPU_INSP["Android GPU Inspector"]
        SYSTRACE["Perfetto GPU counters"]
    end

    subgraph "Driver Layer"
        HAL_G["Graphics HAL"]
        DRIVER["GPU Driver"]
        VALIDATION["VK_LAYER_KHRONOS_validation"]
    end

    subgraph "GPU Hardware"
        GPU["GPU"]
    end

    GL --> RENDERDOC
    GL --> GAPID
    GL --> LAYERS
    GL --> GPU_INSP

    RENDERDOC --> HAL_G
    GAPID --> HAL_G
    LAYERS --> VALIDATION
    GPU_INSP --> HAL_G
    SYSTRACE --> HAL_G

    HAL_G --> DRIVER
    VALIDATION --> DRIVER
    DRIVER --> GPU
```

### 58.11.2 Vulkan Validation Layers

Vulkan validation layers catch API misuse at runtime.  They can be enabled
on Android without recompiling:

```bash
# Push validation layers to device
adb push libVkLayer_khronos_validation.so /data/local/tmp/

# Enable layers for a specific app
adb shell settings put global enable_gpu_debug_layers 1
adb shell settings put global gpu_debug_app com.example.myapp
adb shell settings put global gpu_debug_layers VK_LAYER_KHRONOS_validation
adb shell settings put global gpu_debug_layer_app com.example.myapp

# View validation messages in logcat
adb logcat -s vulkan
```

Common validation errors:

- **Missing synchronization**: Reading a resource before a write is complete.
- **Invalid usage flags**: Using a buffer without the appropriate usage bit.
- **Descriptor set errors**: Binding incompatible or expired descriptors.
- **Render pass errors**: Incorrect attachment usage or subpass dependencies.

### 58.11.3 Android GPU Inspector (AGI)

AGI (formerly GAPID) provides frame-level GPU debugging:

1. **Frame capture**: Intercept a single frame of Vulkan/GLES commands.
2. **State inspection**: Examine the full GPU state at any draw call.
3. **Texture/buffer viewing**: Inspect resource contents.
4. **Shader debugging**: Step through shader execution.
5. **Performance counters**: Read GPU hardware counters.

```bash
# AGI uses a layered approach - push the AGI layer
adb push libgapii.so /data/local/tmp/

# Configure for an app
adb shell am start -n com.example.myapp/.MainActivity \
    --es gapii_interceptor /data/local/tmp/libgapii.so
```

### 58.11.4 RenderDoc

RenderDoc is an open-source frame debugger that supports Android Vulkan:

```bash
# Push RenderDoc layer
adb push libVkLayer_RENDERDOC_Capture.so /data/local/tmp/

# Configure Vulkan layers
adb shell settings put global gpu_debug_layers \
    VK_LAYER_RENDERDOC_Capture
adb shell settings put global gpu_debug_app com.example.myapp
```

### 58.11.5 GPU Profiling with Perfetto

Perfetto integrates with GPU counters on supported hardware:

```protobuf
# gpu_trace.pbtxt
data_sources {
    config {
        name: "gpu.counters"
        gpu_counter_config {
            counter_period_ns: 1000000  # 1ms
            counter_ids: 1              # GPU busy
            counter_ids: 2              # Fragment active
            counter_ids: 3              # Vertex active
        }
    }
}
data_sources {
    config {
        name: "gpu.renderstages"
    }
}
```

Key GPU metrics available through Perfetto:

| Metric | Description |
|--------|-------------|
| GPU Busy | Percentage of time GPU is actively processing |
| Fragment Active | Fragment shader activity |
| Vertex Active | Vertex shader activity |
| GPU Frequency | Current GPU clock speed |
| GPU Memory | VRAM usage |
| Render stages | Per-render-pass timing |

### 58.11.6 overdraw Visualization

Android provides built-in overdraw visualization:

```bash
# Enable GPU overdraw debugging
adb shell setprop debug.hwui.overdraw show

# Disable
adb shell setprop debug.hwui.overdraw false

# Profile GPU rendering (shows colored bars)
adb shell setprop debug.hwui.profile true

# Show GPU rendering as bars on screen
adb shell setprop debug.hwui.profile visual_bars
```

Overdraw color coding:

- **No color**: Drawn once (ideal)
- **Blue**: Overdrawn 1x
- **Green**: Overdrawn 2x
- **Pink**: Overdrawn 3x
- **Red**: Overdrawn 4x+ (problem area)

---

## 58.12 Memory Debugging Tools

### 58.12.1 Memory Analysis Overview

Android provides several layers of memory debugging tools, each targeting
different types of memory issues:

```mermaid
graph TB
    subgraph "Java Memory"
        HPROF["Java heap dump (hprof)"]
        ALLOC["Allocation tracking"]
        GC_LOG["GC logging"]
        LEAK["LeakCanary / AS Leak Detection"]
    end

    subgraph "Native Memory"
        HEAPPROFD_M["heapprofd"]
        MALLOC_DEBUG["malloc debug (libc_malloc_debug)"]
        ASAN["AddressSanitizer (ASan)"]
        HWASAN["HWAddressSanitizer (HWASan)"]
        GWP_ASAN["GWP-ASan (sampling)"]
        MEMTAG["Memory Tagging (MTE)"]
    end

    subgraph "Kernel Memory"
        MEMINFO["/proc/meminfo"]
        PROCMEM["/proc/{pid}/smaps"]
        ION["ION/DMA-BUF tracking"]
        LMK["LMK statistics"]
    end

    subgraph "Analysis Tools"
        DUMPSYS_MEM["dumpsys meminfo"]
        SHOWMAP["showmap"]
        PROCRANK["procrank"]
        LIBMEMUNREACHABLE["libmemunreachable"]
    end
```

### 58.12.2 malloc debug

Android's bionic libc includes a debug malloc implementation that can be
enabled at runtime:

```bash
# Enable malloc debug for a specific app
adb shell setprop libc.debug.malloc.options "backtrace guard"
adb shell am force-stop com.example.myapp   # then relaunch the app

# Available options:
# backtrace[=MAX_FRAMES] - Record allocation backtraces
#                          (default 16 frames, max 256)
# backtrace_size=N       - Only record backtraces for allocations of
#                          exactly N bytes (backtrace_min_size /
#                          backtrace_max_size set a range)
# guard[=SIZE_BYTES]     - Add front (0xaa) and rear (0xbb) guard bytes
#                          to every allocation, verified on free
# fill_on_alloc    - Fill allocated memory with 0xEB
# fill_on_free     - Fill freed memory with 0xEF
# leak_track       - Track all allocations for leak detection
# record_allocs    - Record all allocations to a file

# Dump current allocations
adb shell am dumpheap -n <pid> /data/local/tmp/native_heap.txt
```

### 58.12.3 AddressSanitizer (ASan) and HWASan

ASan and HWASan detect memory errors at runtime with different trade-offs:

| Feature | ASan | HWASan | MTE |
|---------|------|--------|-----|
| Overhead (CPU) | 2x | 1.5-2x | ~3-5% |
| Overhead (Memory) | 2-3x | ~15% | ~3% |
| Detects use-after-free | Yes | Yes | Yes |
| Detects buffer overflow | Yes | Yes | Yes |
| Detects stack corruption | Yes | Yes | No |
| Available builds | Eng only | Eng/userdebug | Arm v8.5+ |
| Sampling | No | No | Can be per-allocation |

### 58.12.4 showmap and procrank

```bash
# Show detailed memory map for a process
adb shell showmap <pid>

# Example output:
#   virtual                     shared   shared  private  private
#      size      RSS      PSS    clean    dirty    clean    dirty  object
#      ----     ----     ----    -----    -----    -----    -----  ------
#     12288     8192     4096        0     4096     4096        0  /system/lib64/libc.so
#      4096     4096     2048     2048        0        0     2048  [anon:stack]
#      ...

# Show memory usage for all processes (sorted by PSS)
adb shell dumpsys meminfo --package <package>

# Detailed per-process memory breakdown
adb shell dumpsys meminfo <pid>
```

### 58.12.5 libmemunreachable

Android includes a built-in leak detector that can scan the heap for
unreachable allocations:

```bash
# Trigger leak detection for a process (libmemunreachable is loaded
# by zygote); the report is printed in the dumpsys output
adb shell dumpsys -t 600 meminfo --unreachable <process>
```

---

## 58.13 ANR Analysis

### 58.13.1 What Causes ANRs

An Application Not Responding (ANR) event occurs in two cases. In the first
case, the main thread of an application does not respond to an input event
within 5 seconds. In the second case, a BroadcastReceiver does not complete
within the timeout period (10 seconds for foreground, 60 seconds for
background).

```mermaid
flowchart TD
    A["User touches screen"] --> B["InputDispatcher sends event"]
    B --> C{"Main thread responds<br/>within 5 seconds?"}
    C -- Yes --> D["Normal operation"]
    C -- No --> E["InputDispatcher triggers ANR"]
    E --> F["ActivityManager notifies"]
    F --> G["Dump thread stacks"]
    G --> H["Write to /data/anr/trace_NN<br/>(via tombstoned)"]
    F --> I["Show 'App not responding' dialog"]
```

### 58.13.2 Finding ANR Information

ANR traces are stored in multiple locations:

```bash
# Current ANR traces (one trace_NN file per incident, written by tombstoned)
adb shell ls /data/anr/
adb pull /data/anr/ .

# In a bugreport, search for:
# 1. The ANR section
grep -n "ANR in" bugreport-*.txt

# 2. The thread dump at the time of ANR
grep -n "Cmd line:" bugreport-*.txt

# 3. CPU usage at ANR time
grep -A 20 "CPU usage from" bugreport-*.txt
```

### 58.13.3 Reading ANR Traces

A typical ANR trace dump includes:

```
----- pid 12345 at 2024-01-15 14:30:00.123 -----
Cmd line: com.example.myapp
Build fingerprint: 'google/crosshatch/crosshatch:14/...'

"main" prio=5 tid=1 Blocked
  | group="main" sCount=1 ucsCount=0 flags=1 obj=0x72345678
  | sysTid=12345 nice=-10 cgrp=top-app sched=0/0 handle=0x7654321
  | state=S schedstat=( 1234567890 234567890 12345 )
  | stack=0x7ff0000000-0x7ff0002000 stackSize=8192KB
  at com.example.myapp.MyDatabase.query(MyDatabase.java:123)
  - waiting to lock <0xabcdef01> (a java.lang.Object)
    held by thread 15
  at com.example.myapp.MainActivity.onResume(MainActivity.java:45)
  at android.app.Activity.performResume(Activity.java:8321)
  ...

"DatabaseThread" prio=5 tid=15 Runnable
  | group="main" sCount=0 ucsCount=0 flags=0 obj=0x72345679
  at com.example.myapp.MyDatabase.bulkInsert(MyDatabase.java:456)
  ...
```

**Analysis steps:**

1. **Identify the blocked thread**: The main thread shows state "Blocked"
   and is waiting to lock an object held by another thread.

2. **Find the holder**: Thread 15 ("DatabaseThread") holds the lock and is
   performing a bulk insert operation.

3. **Root cause**: A long-running database operation on a background thread
   holds a lock that the main thread needs during `onResume()`.

### 58.13.4 Common ANR Patterns

| Pattern | Main Thread State | Root Cause |
|---------|-------------------|------------|
| Lock contention | Blocked (waiting to lock) | Background thread holds lock |
| I/O on main thread | Native (in read/write) | Disk/network access on main |
| Binder stall | Native (in binder transaction) | Remote service is slow |
| Deadlock | Blocked (circular wait) | Two threads waiting on each other |
| GC pause | WaitingForGcToComplete | Heavy allocation pressure |
| CPU starvation | Runnable (but not running) | Other processes consuming CPU |

### 58.13.5 Preventing ANRs

```bash
# Flash the screen when StrictMode violations occur (the Developer-options
# "Strict mode enabled" toggle); the policies themselves are set in app
# code via StrictMode.setThreadPolicy()
adb shell setprop persist.sys.strictmode.visual true

# Monitor ANR frequency with dumpsys
adb shell dumpsys activity processes | grep -A 5 "ANR"

# Get details on the last ANR (and its captured trace file)
adb shell dumpsys activity lastanr
adb shell dumpsys activity lastanr-traces
```

---

## 58.14 Cross-Tool Integration

### 58.14.1 How the Tools Complement Each Other

No single tool tells the complete story.  The following table shows which
tool to reach for based on the layer you need to investigate:

```mermaid
graph LR
    subgraph "Problem Identification"
        LOGCAT_ID["logcat<br/>(errors, warnings)"]
        DUMPSYS_ID["dumpsys gfxinfo<br/>(frame stats)"]
        BUGREPORT_ID["bugreport<br/>(full snapshot)"]
    end

    subgraph "Temporal Analysis"
        PERFETTO_TA["Perfetto<br/>(timeline of events)"]
        WINSCOPE_TA["Winscope<br/>(window state over time)"]
    end

    subgraph "Statistical Profiling"
        SIMPLEPERF_SP["simpleperf<br/>(CPU hotspots)"]
        HEAPPROFD_SP["heapprofd<br/>(allocation hotspots)"]
    end

    subgraph "Crash Analysis"
        TOMB_CA["Tombstones<br/>(native crashes)"]
        LOGCAT_CA["logcat<br/>(Java crashes + ANR)"]
    end

    subgraph "State Inspection"
        DUMPSYS_SI["dumpsys<br/>(service state)"]
        PROCFS["/proc filesystem<br/>(kernel state)"]
    end

    LOGCAT_ID --> PERFETTO_TA
    DUMPSYS_ID --> PERFETTO_TA
    PERFETTO_TA --> SIMPLEPERF_SP
    PERFETTO_TA --> HEAPPROFD_SP
    BUGREPORT_ID --> TOMB_CA
    BUGREPORT_ID --> DUMPSYS_SI
```

### 58.14.2 Combining Perfetto with simpleperf

A common workflow is to use Perfetto to identify _when_ performance issues
occur, then use simpleperf to identify _why_ at the CPU level:

1. **Perfetto trace**: Reveals that the main thread's `doFrame` takes 35ms
   during a scroll, and most of the time is in `draw()`.

2. **simpleperf record**: Targeted at the time window and thread identified
   by Perfetto, reveals that `SkImage::makeTextureImage()` is the CPU
   bottleneck.

3. **heapprofd**: Confirms that each frame allocates new bitmaps rather than
   reusing cached ones.

### 58.14.3 bugreport as a Starting Point

For issues reported by users (where you cannot interactively collect traces),
the bugreport serves as the entry point:

```mermaid
flowchart TD
    BUG["Receive bugreport.zip"]
    BUG --> UNZIP["Unzip and read main text"]

    UNZIP --> CRASH{"Contains crashes?"}
    CRASH -- Yes --> TOMB_ANAL["Analyze tombstone sections"]
    CRASH -- No --> ANR_CHECK{"Contains ANR?"}

    ANR_CHECK -- Yes --> ANR_ANAL["Read ANR trace files"]
    ANR_CHECK -- No --> PERF_CHECK{"Performance complaint?"}

    PERF_CHECK -- Yes --> GFXINFO["Read dumpsys gfxinfo section"]
    PERF_CHECK -- No --> STATE["Read relevant dumpsys sections"]

    TOMB_ANAL --> REPRODUCE["Reproduce on local device"]
    ANR_ANAL --> REPRODUCE
    GFXINFO --> REPRODUCE

    REPRODUCE --> LIVE_DEBUG["Use Perfetto + simpleperf<br/>for detailed analysis"]
```

---

## 58.15 Advanced Topics

### 58.15.1 Custom Perfetto Data Sources

You can create custom Perfetto data sources in framework or app code:

```cpp
#include <perfetto/tracing.h>

// Define a custom data source
class MyDataSource : public perfetto::DataSource<MyDataSource> {
 public:
  void OnSetup(const SetupArgs&) override {}
  void OnStart(const StartArgs&) override {}
  void OnStop(const StopArgs&) override {}
};

PERFETTO_DECLARE_DATA_SOURCE_STATIC_MEMBERS(MyDataSource);
PERFETTO_DEFINE_DATA_SOURCE_STATIC_MEMBERS(MyDataSource);

// Register
perfetto::DataSourceDescriptor dsd;
dsd.set_name("com.example.my_data_source");
MyDataSource::Register(dsd);

// Write trace events
MyDataSource::Trace([](MyDataSource::TraceContext ctx) {
    auto packet = ctx.NewTracePacket();
    packet->set_timestamp(perfetto::TrackEvent::GetTraceTimeNs());
    // ... fill packet fields
});
```

### 58.15.2 Custom atrace Categories

Framework services can register custom atrace categories:

```cpp
#define ATRACE_TAG ATRACE_TAG_APP

void MyService::processRequest() {
    ATRACE_CALL();  // Traces the full function

    {
        ATRACE_NAME("decode_phase");
        // ... decoding work
    }

    {
        ATRACE_NAME("render_phase");
        // ... rendering work
    }

    ATRACE_INT("queue_depth", queue_.size());  // Counter
}
```

### 58.15.3 Kernel ftrace Direct Access

For kernel-level debugging beyond what Perfetto exposes, you can access
ftrace directly:

```bash
# Mount tracefs if needed
adb shell mount -t tracefs tracefs /sys/kernel/tracing

# List available events
adb shell cat /sys/kernel/tracing/available_events | head -20

# Enable specific events
adb shell "echo 1 > /sys/kernel/tracing/events/sched/sched_switch/enable"
adb shell "echo 1 > /sys/kernel/tracing/events/sched/sched_wakeup/enable"

# Set buffer size
adb shell "echo 4096 > /sys/kernel/tracing/buffer_size_kb"

# Start tracing
adb shell "echo 1 > /sys/kernel/tracing/tracing_on"

# ... reproduce issue ...

# Stop and read
adb shell "echo 0 > /sys/kernel/tracing/tracing_on"
adb shell cat /sys/kernel/tracing/trace > ftrace_output.txt
```

### 58.15.4 Remote Debugging with lldb

For interactive native debugging:

```bash
# Start lldb-server on device
adb push lldb-server /data/local/tmp/
adb shell /data/local/tmp/lldb-server platform \
    --listen "*:5039" --server

# On host
lldb
(lldb) platform select remote-android
(lldb) platform connect connect://localhost:5039
(lldb) process attach --pid <pid>

# Or use the convenience script
python3 development/scripts/lldbclient.py -p <pid>
```

### 58.15.5 strace and seccomp Considerations

`strace` can be useful for system call tracing, but note that Android's
seccomp filters may interfere:

```bash
# Trace system calls for a process
adb shell strace -f -p <pid> -o /data/local/tmp/strace.txt

# Trace a specific command
adb shell strace -f -e trace=open,read,write ls /data/

# Note: strace adds significant overhead and should not be used
# for performance-sensitive measurements
```

### 58.15.6 GDB vs LLDB

Android has migrated from GDB to LLDB for native debugging:

| Feature | GDB (legacy) | LLDB (current) |
|---------|-------------|----------------|
| Primary tool | `gdbclient.py` | `lldbclient.py` |
| Server | `gdbserver` | `lldb-server` |
| Script language | Python (GDB API) | Python (LLDB API) |
| Integration | NDK r24 and earlier | NDK r25+ |
| Platform support | Deprecated | Active development |

For legacy GDB workflows, `tools/security/gdb/` retains three Python helpers:

- **`heap_print/heap_print_script.py`**: Defines `watch_heap` and `print_ptr`
  to track dynamic allocations in `HeapMapping` and dump pointed-to bytes in hex,
  reporting unmapped addresses after `free` or `delete[]`.
- **`gdb_json_printer/gdb_json_printer/printers.py`**: Registers GDB pretty
  printers (loaded via `gdbinit`) that serialize structs, pointers, primitives,
  enums, and cycle-checked visited objects to JSON.
- **`parameters_extract.py`**: Uses `RecordPoint` breakpoints to capture
  function arguments across calls in a recorded crash stacktrace.

### 58.15.7 Debugging SELinux Denials

SELinux audit messages appear in logcat and can block debugging tools:

```bash
# Find SELinux denials
adb logcat -d | grep "avc:  denied"

# Check current SELinux mode
adb shell getenforce

# Temporarily set permissive (userdebug builds only)
adb shell setenforce 0

# Generate a policy fix from denials
adb logcat -d | grep "avc:" | audit2allow -p policy
```

---

## 58.16 Performance Debugging Properties Reference

Android provides numerous system properties that control debugging behavior:

| Property | Values | Effect |
|----------|--------|--------|
| `debug.debuggerd.wait_for_debugger` | `true`/`false` | Pause on crash for debugger attachment |
| `debug.hwui.overdraw` | `show`/`false` | GPU overdraw visualization |
| `debug.hwui.profile` | `true`/`visual_bars` | GPU rendering profiling |
| `debug.hwui.show_dirty_regions` | `true`/`false` | Highlight invalidated regions |
| `debug.layout` | `true`/`false` | Show layout bounds |
| `persist.logd.size` | Size (e.g., `16M`) | Default log buffer size |
| `persist.logd.size.<buffer>` | Size | Per-buffer log size |
| `debug.atrace.tags.enableflags` | Bitmask | Force-enable atrace categories |
| `persist.traced.enable` | `1`/`0` | Enable/disable Perfetto daemon |
| `dalvik.vm.dex2oat-threads` | Integer | DEX compilation thread count |
| `debug.stagefright.omx_default_rank` | Integer | Media codec selection |

---

## 58.17 Quick Reference Card

### Starting Data Collection

```bash
# Logcat (continuous)
adb logcat -v threadtime

# Perfetto (10-second system trace)
adb shell perfetto -o /data/misc/perfetto-traces/trace \
    -t 10s sched freq idle am wm gfx view

# simpleperf (CPU profile)
adb shell simpleperf record --app <pkg> --call-graph dwarf \
    --duration 10 -o /data/local/tmp/perf.data

# heapprofd (memory profile)
adb shell perfetto -c /data/local/tmp/heap.pbtxt \
    -o /data/misc/perfetto-traces/heap.perfetto-trace

# bugreport (full snapshot)
adb bugreport ./bugreport.zip

# dumpsys (service state)
adb shell dumpsys <service>

# Tombstone (after crash)
adb shell ls /data/tombstones/
```

### Analyzing Results

```bash
# Perfetto trace -> Perfetto UI
# Open ui.perfetto.dev, load trace file

# simpleperf -> report
simpleperf report -i perf.data -g

# simpleperf -> flame graph HTML
python simpleperf/scripts/report_html.py -i perf.data

# Tombstone -> symbolize
ndk-stack -sym path/to/symbols/ < tombstone_00

# bugreport -> Battery Historian
# Upload to bathist.ef.lc

# trace_processor -> SQL analysis
trace_processor_shell trace.perfetto-trace
```

### Emergency Commands

```bash
# Process is hung - get Java traces
adb shell kill -3 <pid>
adb shell ls /data/anr/       # then pull the newest trace_NN file
adb pull /data/anr/ .

# Process is hung - get native backtrace
adb shell debuggerd -b <pid>

# System is slow - quick CPU check
adb shell top -n 1

# System is slow - quick memory check
adb shell cat /proc/meminfo

# System is slow - quick I/O check
adb shell cat /proc/diskstats

# App crashed - get tombstone
adb shell cat /data/tombstones/tombstone_00

# ANR occurred - get traces
adb pull /data/anr/ .
```

---

## 58.18  Profiling Module: Mainline-Delivered Profiling for Apps

Android 15 introduced the **Profiling Mainline Module**
(`com.android.profiling`), which wraps Perfetto, heapprofd, and simpleperf
behind a safe, rate-limited API. Any app can call this API without root
access or special permissions.  This section examines how the module integrates with
the debugging tools covered earlier in this chapter.

Because it ships as a Mainline module, the Profiling subsystem evolves on its
own train rather than with the platform dessert.  Android 17 (`CINNAMON_BUN`,
SDK 37) is a substantial step. It adds the system-side **anomaly detector**
(Section 58.19). It grows the trigger catalog from two types to twelve
(Section 58.18.5). It also adds result-delivery acknowledgement plus automatic
cleanup of stale result files.

In Android 17 QPR2, core triggers, delivery acknowledgement, and
`AnomalyDetectorService` ship unflagged (Sections 58.18.5, 58.18.7, and 58.19.2).
Newer additions such as `old_files_cleanup` and `profiling_26q4` remain guarded
by aconfig flags in `packages/modules/Profiling/flags/flags.aconfig`.  A module
OTA can therefore enable those guarded features without a platform release.

### 58.18.1  Motivation

Before the Profiling module, collecting system traces or heap profiles from
production devices required either:

1. **Root access** (to run `perfetto` or `heapprofd` directly), or
2. **Developer options** enabled on-device, or
3. **Android Studio** attached via USB.

None of these work for production crash investigation.  The Profiling module
solves this by allowing apps to request profiling programmatically, with
results redacted to contain only the requesting app's own data.

### 58.18.2  Integration Architecture

```mermaid
graph TB
    subgraph "App Process"
        APP["Application"]
        PM["ProfilingManager<br/>(android.os)"]
        RESULT["ProfilingResult<br/>(file path + status)"]
    end

    subgraph "Profiling Module (system_server)"
        PS["ProfilingService"]
        RL["RateLimiter"]
        CFG["Configs"]
        SESSION["TracingSession"]
    end

    subgraph "Perfetto Infrastructure"
        PERFETTO["perfetto CLI"]
        TRACED["traced<br/>(Perfetto daemon)"]
        PRODUCERS["Data Sources<br/>(ftrace, heapprofd,<br/>perf_events, java_hprof)"]
    end

    subgraph "Privacy Layer"
        REDACTOR["trace_redactor<br/>(APEX binary)"]
    end

    subgraph "Storage"
        TEMP["/data/misc/perfetto-traces/profiling/"]
        APPFILES["app/files/profiling/*.perfetto-trace"]
    end

    APP -->|"requestProfiling(TYPE, params)"| PM
    PM -->|Binder| PS
    PS --> RL
    RL -->|cost check| SESSION
    SESSION --> CFG
    CFG -->|"TraceConfig proto"| PERFETTO
    PERFETTO --> TRACED
    TRACED --> PRODUCERS
    PERFETTO -->|raw trace| TEMP
    TEMP --> REDACTOR
    REDACTOR -->|redacted trace| APPFILES
    PS -->|"sendResult(path)"| PM
    PM --> RESULT
    RESULT --> APP
```

### 58.18.3  How ProfilingService Drives Perfetto

When `ProfilingService` receives a `requestProfiling()` call, the flow is:

1. **Rate limit check** -- The `RateLimiter` uses a cost-based sliding window
   (per-hour, per-day, per-week) at both system and per-process levels.  If
   the request exceeds the budget, the callback receives
   `ERROR_FAILED_RATE_LIMIT_SYSTEM` or `ERROR_FAILED_RATE_LIMIT_PROCESS`.

2. **Config generation** -- The `Configs` class builds a Perfetto
   `TraceConfig` protobuf tailored to the request type.  The mapping from
   `ProfilingManager` types to Perfetto data sources:

   | ProfilingManager Type | Perfetto DataSourceConfig | Underlying tool |
   |-----------------------|--------------------------|-----------------|
   | `PROFILING_TYPE_SYSTEM_TRACE` | `FtraceConfig` + `ProcessStatsConfig` | `traced_probes` (ftrace) |
   | `PROFILING_TYPE_HEAP_PROFILE` | `HeapprofdConfig` | `heapprofd` |
   | `PROFILING_TYPE_STACK_SAMPLING` | `PerfEventConfig` | `traced_perf` (simpleperf backend) |
   | `PROFILING_TYPE_JAVA_HEAP_DUMP` | `JavaHprofConfig` | ART hprof producer |

3. **Perfetto invocation** -- `ProfilingService` launches the `perfetto` CLI
   as a child process with the generated config.  The output goes to
   `/data/misc/perfetto-traces/profiling/`.

4. **Session monitoring** -- A `TracingSession` object tracks the state
   machine:

   ```
   REQUESTED -> APPROVED -> PROFILING_STARTED -> PROFILING_FINISHED ->
   REDACTED -> COPIED_FILE -> NOTIFIED_REQUESTER -> CLEANED_UP
   ```

   with `ERROR_OCCURRED` as the failure state.

   The service periodically checks if the Perfetto process has finished
   (every `PROFILING_DEFAULT_RECHECK_DELAY_MS` = 5 seconds).

5. **Trace redaction** -- For system traces, the `trace_redactor` binary
   (bundled in the APEX) filters the raw trace to include only data from the
   requesting UID.  This strips scheduling events, memory maps, and other
   data belonging to other processes.

6. **File transfer** -- The redacted file is transferred to the app's private
   storage (`/data/data/<pkg>/files/profiling/`) via a `ParcelFileDescriptor`
   passed over Binder.  The app receives a `ProfilingResult` with the file
   path.

### 58.18.4  Perfetto Config Construction

The `Configs` class translates high-level parameters to Perfetto protobufs.
Each profiling type has DeviceConfig-controlled bounds:

**System Trace** (wraps ftrace + process stats):

```java
// Source: packages/modules/Profiling/service/java/.../Configs.java
// Generated TraceConfig includes:

TraceConfig.Builder config = TraceConfig.newBuilder();
config.setDurationMs(durationMs);         // clamped to [min, max]

// Buffer 1: ftrace data (ring buffer)
config.addBuffers(bufferConfig);

// Data source 1: ftrace
DataSourceConfig.Builder ftraceDs = DataSourceConfig.newBuilder();
ftraceDs.setName("linux.ftrace");
FtraceConfig.Builder ftrace = FtraceConfig.newBuilder();
ftrace.addFtraceEvents("sched/sched_switch");
ftrace.addFtraceEvents("power/suspend_resume");
// ... more events

// Data source 2: process stats
DataSourceConfig.Builder procDs = DataSourceConfig.newBuilder();
procDs.setName("linux.process_stats");
```

**Heap Profile** (wraps heapprofd):

```java
DataSourceConfig.Builder heapDs = DataSourceConfig.newBuilder();
heapDs.setName("android.heapprofd");
HeapprofdConfig.Builder heapprofd = HeapprofdConfig.newBuilder();
heapprofd.addProcessCmdline(packageName);
heapprofd.setSamplingIntervalBytes(samplingInterval);  // Poisson sampling
heapprofd.setBlockClient(false);
```

**Stack Sampling** (wraps perf_events / simpleperf backend):

```java
DataSourceConfig.Builder perfDs = DataSourceConfig.newBuilder();
perfDs.setName("linux.perf");

// Timebase: what to sample, and how often
PerfEvents.Timebase timebase = PerfEvents.Timebase.newBuilder()
    .setCounter(PerfEvents.Counter.SW_CPU_CLOCK)
    .setFrequency(frequencyHz)            // e.g. 100 Hz
    .setTimestampClock(PerfEvents.PerfClock.PERF_CLOCK_MONOTONIC)
    .build();

// Scope the callstack sampling to the target package
PerfEventConfig.Scope scope = PerfEventConfig.Scope.newBuilder()
    .addTargetCmdline(packageName)
    .build();
PerfEventConfig.CallstackSampling callstackSampling =
    PerfEventConfig.CallstackSampling.newBuilder()
        .setScope(scope)
        .build();

PerfEventConfig.Builder perf = PerfEventConfig.newBuilder()
    .setTimebase(timebase)
    .setCallstackSampling(callstackSampling);
```

**Java Heap Dump** (wraps ART hprof):

```java
DataSourceConfig.Builder hprofDs = DataSourceConfig.newBuilder();
hprofDs.setName("android.java_hprof");
JavaHprofConfig.Builder hprof = JavaHprofConfig.newBuilder();
hprof.addProcessCmdline(packageName);
```

When `Flags.improveCallstackStateInvalidation()`
(`packages/modules/Profiling/flags/flags.aconfig:116-125`, enabled in `cp4a`) is
active, `Configs.java:1097-1112,1208-1239` computes `clearPeriodMs` from buffer
size and write-speed settings. It applies `IncrementalStateConfig` only when the
buffer fill policy is `RING_BUFFER`, preventing unnecessary incremental-state
clears on `DISCARD` traces.

### 58.18.5  System-Triggered Profiling

Beyond on-demand requests, the Profiling module supports **triggers** --
system events that automatically produce profiling data without any app
action at the time of the event.

```mermaid
sequenceDiagram
    participant App as Application
    participant PM as ProfilingManager
    participant PS as ProfilingService
    participant BG as Background Trace (perfetto)

    Note over PS,BG: System maintains periodic background traces

    App->>PM: addProfilingTriggers([ANR, FULLY_DRAWN])
    PM->>PS: Store triggers for UID

    Note over App: ANR occurs

    PS->>PS: processTrigger(uid, ANR)
    PS->>BG: Clone trace snapshot
    BG-->>PS: Raw trace file
    PS->>PS: Redact trace
    PS->>PM: sendResult(redacted file)
    PM->>App: Consumer<ProfilingResult> callback
```

The background trace runs periodically (default ~24 hours, jittered between
18--30 hours).  When a trigger fires, `ProfilingService` calls
`processTrigger()` which snapshots the ring buffer.

The trigger type constants are defined in
`packages/modules/Profiling/framework/java/android/os/ProfilingTrigger.java`.
Android 15 shipped two triggers (`APP_FULLY_DRAWN` and `ANR`).  Android 17
expands the set to twelve.  In QPR2, `ProfilingTrigger` drops the runtime
`@FlaggedApi` guards on those triggers, though legacy declarations remain in
`packages/modules/Profiling/flags/flags.aconfig`:

| Trigger (`TRIGGER_TYPE_*`) | Value | When it fires | Since |
|----------------------------|-------|---------------|-------|
| `APP_FULLY_DRAWN` | 1 | After `reportFullyDrawn()` on cold start | 15 |
| `ANR` | 2 | ANR detected for the app | 15 |
| `APP_REQUEST_RUNNING_TRACE` | 3 | App calls `requestRunningSystemTrace()` | 17 |
| `KILL_FORCE_STOP` | 4 | User force-stops the app | 17 |
| `KILL_RECENTS` | 5 | User swipes app from Recents | 17 |
| `KILL_TASK_MANAGER` | 6 | User kills app from the Task Manager | 17 |
| `OOM` | 7 | App killed by the low-memory killer / OOM | 17 |
| `ANOMALY` | 8 | Anomaly detector fires (see Section 58.19) | 17 |
| `KILL_EXCESSIVE_CPU_USAGE` | 9 | App killed for excessive CPU use | 17 |
| `COLD_START` | 10 | Cold-start launch detected | 17 |
| `APP_COMPAT` | 11 | App-compat change applied to the app | 17 |

(`TRIGGER_TYPE_NONE = 0` is the sentinel for "not trigger-initiated".)
Without any flag guard, `ProfilingTrigger.isValidRequestTriggerType()`
(`ProfilingTrigger.java:278-290`) accepts all eleven non-zero trigger types.
`ProfilingService.addTrigger()` (`ProfilingService.java:3317`) enforces the
same check.  The `ANOMALY` trigger is the bridge to the anomaly-detector
subsystem added in Android 17, covered in Section 58.19.

### 58.18.6  Rate Limiting Details

The `RateLimiter` prevents abuse through a multi-tier cost model:

```
// Source: packages/modules/Profiling/service/java/.../RateLimiter.java

// Default cost budgets:
System-wide:  20/hour,  50/day,  150/week
Per-process:  10/hour,  20/day,   30/week

// Cost per session:
App-initiated:       10 units
System-triggered:     5 units
```

Rate limiter state is persisted to disk on each update by default
(`DEFAULT_PERSIST_TO_DISK_FREQUENCY_MS = 0`, with an optional
DeviceConfig-controlled throttling interval) and survives reboots.  For
local testing, disable with:

```bash
# Disable rate limiting
adb shell device_config put profiling_testing rate_limiter.disabled true

# Set testing package for triggers (bypasses system rate limit)
adb shell device_config put profiling_testing \
    system_triggered_profiling.testing_package_name com.example.myapp

# Enable debug mode (retains temporary files for inspection)
adb shell device_config put profiling_testing \
    delete_temporary_results.disabled true
```

### 58.18.7  Result Delivery and Queued Results

Results are delivered through Binder callbacks.  If the app is not running
when a result is ready (common for system-triggered profiling), the service
**queues** the result and retries delivery:

- Maximum retry count: 3 (configurable via `DEFAULT_MAX_RESULT_REDELIVERY_COUNT`)
- Maximum retention: 7 days (`QUEUED_RESULT_MAX_RETAINED_DURATION_MS`)
- Queued results are persisted to disk as protobuf

When the app next registers a global listener via
`registerForAllProfilingResults()`, queued callbacks are delivered.

Android 17 tightens this loop with two refinements.  The first ships
unconditionally in QPR2, while the second remains flag-guarded:

- **Delivery acknowledgement**.  After the app's callback consumes a queued
  result, `ProfilingManager` calls back into the service
  (`mProfilingService.notifyResultDelivered(...)`, see
  `packages/modules/Profiling/framework/java/android/os/ProfilingManager.java`).
  QPR2 removes the `notify_result_delivered` flag guard so this
  acknowledgement always runs.  As a result, the service knows that the app
  received the result and drops it from the queue instead of retrying to the
  retention ceiling.

- **Old-file cleanup** (`old_files_cleanup`).  When `Flags.oldFilesCleanup()`
  is enabled, delivered result files are garbage-collected on both the service
  side and the app side.  Trigger-driven traces that pile up over days then do
  not leak disk in the app's private storage.

### 58.18.8  Practical Usage Patterns

**Pattern 1: One-shot system trace**

```java
ProfilingManager pm = context.getSystemService(ProfilingManager.class);

// Use AndroidX wrappers for parameter construction (recommended)
Bundle params = new Bundle();  // or use androidx.core.os.Profiling helpers

pm.requestProfiling(
    ProfilingManager.PROFILING_TYPE_SYSTEM_TRACE,
    params,
    "my-startup-trace",           // tag for filename
    cancellationSignal,
    executor,
    result -> {
        if (result.getErrorCode() == ProfilingResult.ERROR_NONE) {
            File trace = new File(result.getResultFilePath());
            // Upload trace to your analytics backend
        }
    });
```

**Pattern 2: Register for ANR and cold-start triggers**

```java
ProfilingManager pm = context.getSystemService(ProfilingManager.class);

// Register a global listener (survives individual requests)
pm.registerForAllProfilingResults(executor, result -> {
    Log.d(TAG, "Profiling result: " + result.getResultFilePath()
        + " trigger: " + result.getTriggerType());
    uploadTrace(result);
});

// Register triggers for automatic collection
List<ProfilingTrigger> triggers = List.of(
    new ProfilingTrigger.Builder(ProfilingTrigger.TRIGGER_TYPE_ANR).build(),
    new ProfilingTrigger.Builder(
        ProfilingTrigger.TRIGGER_TYPE_APP_FULLY_DRAWN).build()
);
pm.addProfilingTriggers(triggers);
```

**Pattern 3: Quick heap profile for memory investigation**

```java
pm.requestProfiling(
    ProfilingManager.PROFILING_TYPE_HEAP_PROFILE,
    params,
    "memory-leak-investigation",
    null,  // no cancellation
    executor,
    result -> {
        // Open in Perfetto UI: ui.perfetto.dev
        // or analyze with trace_processor
    });
```

### 58.18.9  Integration with Other Debugging Tools

The Profiling module complements the tools covered earlier in this chapter:

| Scenario | Tool(s) | Profiling Module role |
|----------|---------|---------------------|
| Production ANR investigation | Perfetto + trace_processor | Auto-captures system trace at ANR via trigger |
| Startup performance regression | Perfetto | Auto-captures trace at `reportFullyDrawn()` |
| Memory leak triage | heapprofd | Provides safe, rate-limited heap profiling API |
| CPU hotspot identification | simpleperf | Exposes stack sampling via `PROFILING_TYPE_STACK_SAMPLING` |
| Java memory analysis | ART hprof | Exposes heap dumps via `PROFILING_TYPE_JAVA_HEAP_DUMP` |

The key advantage over the direct use of the underlying tools is that the
Profiling module handles:

- **Privacy**: Trace redaction makes sure that apps see only their own data.
- **Rate limiting**: Prevents runaway profiling from impacting device
  performance.

- **Delivery**: Results are placed in the app's private storage with Binder
  callbacks.

- **Persistence**: The module queues system-triggered results and delivers
  them later.

### 58.18.10  Key Source Paths

| Component | Path |
|-----------|------|
| ProfilingManager | `packages/modules/Profiling/framework/java/android/os/ProfilingManager.java` |
| ProfilingResult | `packages/modules/Profiling/framework/java/android/os/ProfilingResult.java` |
| ProfilingTrigger | `packages/modules/Profiling/framework/java/android/os/ProfilingTrigger.java` |
| ProfilingService | `packages/modules/Profiling/service/java/com/android/os/profiling/ProfilingService.java` |
| Configs (Perfetto config gen) | `packages/modules/Profiling/service/java/com/android/os/profiling/Configs.java` |
| RateLimiter | `packages/modules/Profiling/service/java/com/android/os/profiling/RateLimiter.java` |
| TracingSession | `packages/modules/Profiling/service/java/com/android/os/profiling/TracingSession.java` |
| IProfilingService.aidl | `packages/modules/Profiling/aidl/android/os/IProfilingService.aidl` |
| APEX config | `packages/modules/Profiling/apex/Android.bp` |
| AnomalyDetectorService | `packages/modules/Profiling/anomaly-detector/service/java/.../AnomalyDetectorService.java` |

For local diagnostics, `ProfilingService` registers a `dumpsys profiling_service`
handler (`ProfilingService.java:4809-4826`, gated by `Flags.profiling26q4()`)
for state inspection.  `ProfilingShellCommand.java` adds action commands
(`add-trigger`, `trigger`, `request-profiling`, `clear-queue`, `enable-logs`,
and `enable-long-dumpsys`).  Enabled in `cp4a`
(`packages/modules/Profiling/flags/flags.aconfig:110-114`), `profiling_26q4`
also records trigger, delivery, background-trace, and request ring buffers
(`ProfilingService.java:733-762,2007-2029,4785-4805`).

---

## 58.19 The Anomaly Detector

Android 17 adds a second pillar to the Profiling module: an on-device
**anomaly detector**.  `ProfilingManager` is pull-based: an app asks for a
trace.  The anomaly detector is push-based.  A privileged controller installs
*rules* that describe misbehavior.  The system watches continuous signals for
those conditions.  When a rule matches, the system raises an `AnomalyReport`
that can automatically capture a Perfetto trace through the Profiling
pipeline.

The code lives in its own directory, `packages/modules/Profiling/anomaly-detector/`, and
ships in the same `com.android.profiling` APEX.

### 58.19.1 Why a Detector in the Platform

The motivating problem is "the app that quietly hurts the device".  Such
an app is a background process.  It hammers a `system_server` binder
interface, leaks memory until it trips the runtime limit, or otherwise
degrades the system, but it never crashes.  Catching these after the fact from
a bugreport is slow, and asking every app to instrument itself does not scale.

With the anomaly detector, the platform (or an OEM's privileged system app)
declares the condition once.  The system then both *detects* the condition and
*reacts* to it.  The canonical reaction is "grab a trace at the moment it
happens".  This reaction uses the same redacted, rate-limited Profiling
plumbing from Section 58.18.

### 58.19.2 The Rule API

The public surface is `AnomalyDetectorManager`
(`packages/modules/Profiling/anomaly-detector/framework/java/android/os/profiling/anomaly/AnomalyDetectorManager.java`),
a `@SystemApi` system service registered under
`Context.ANOMALY_DETECTOR_SERVICE` ("`anomaly_detector`").  In Android 17 QPR2,
`SystemServer` starts `AnomalyDetectorService` unconditionally
(`frameworks/base/services/java/com/android/server/SystemServer.java:3100-3105`),
and all `@FlaggedApi` and runtime checks for `anomaly_detector_core_c` are
removed.  It exposes a single primary call:

```java
// AnomalyDetectorManager (SystemApi, PRIVILEGED_APPS, requires
// CONFIGURE_ANOMALY_DETECTOR, @RequiresApi(37))
public void setAnomalyDetectorRules(@NonNull Set<Rule> rules);
```

Important properties baked into the API contract:

- **One controller per device.** Only a single privileged application may set
  rules; a second caller is rejected.  This way, the detector does not become a
  free-for-all of competing policies.

- **Replace, not merge.** Each call replaces the full rule set, and an empty
  set disables detection entirely.

- **Permission-guarded.** The caller needs the signature/privileged
  `CONFIGURE_ANOMALY_DETECTOR` permission.

A `Rule`
(`packages/modules/Profiling/anomaly-detector/framework/java/android/os/profiling/anomaly/Rule.java`)
is built with a name and a *condition*.  Android 17 ships
`CONDITION_TYPE_BINDER_SPAM`, parameterized through bundle keys such as
`BUNDLE_KEY_CONDITION_BINDER_SPAM_INTERFACE_NAME`, `..._METHOD_NAME`,
`..._CALL_LIMIT`, and `..._BINDER_CALL_INTERVAL_MILLIS`.  In other words,
"more than N calls to this interface/method within this interval is an anomaly".
Android 17 QPR2 adds `CONDITION_TYPE_FLEXIBLE_RULE` behind a beta flag for
general AST-based rules (Section 58.19.6).  Rules cross the binder boundary to
the service as `RuleParcel` objects via `IAnomalyDetectorService.setRules()`.

### 58.19.3 Detector Architecture

Internally the detector is a small pipeline of three pluggable roles, each
with its own registry.  New signal sources, detectors, and reactions can be
added, and the core stays unchanged:

```mermaid
graph LR
    subgraph "Privileged Controller App"
        CTRL["AnomalyDetectorManager.setAnomalyDetectorRules(rules)"]
    end

    subgraph "AnomalyDetectorService (system_server side of APEX)"
        SVC["AnomalyDetectorService"]
        COLL["SignalCollector<br/>(BinderSpam)"]
        DET["AnomalyDetector<br/>(BinderSpamAnomalyDetector)"]
        REP["AnomalyReport"]
        HREG["AnomalyHandlerRegistry"]
        PH["ProfileAnomalyHandler"]
        LH["LogAnomalyHandler"]
    end

    subgraph "Reaction"
        PROF["ProfilingService<br/>(TRIGGER_TYPE_ANOMALY)"]
        LOGCAT["logcat"]
    end

    CTRL -->|"setRules (RuleParcel)"| SVC
    SVC --> COLL
    COLL -->|"SignalCollectorData"| DET
    DET -->|"match"| REP
    REP --> HREG
    HREG --> PH
    HREG --> LH
    PH -->|"capture trace"| PROF
    LH -->|"record"| LOGCAT
```

The three roles, all under
`packages/modules/Profiling/anomaly-detector/service/java/com/android/os/profiling/anomaly/`:

| Role | Type | Example | What it does |
|------|------|---------|--------------|
| Signal collector | `collector/SignalCollector.java` | `collector/binder/BinderSpamConfig.java` + `BinderSpamData.java` | Subscribes to a raw signal (here, per-interface binder call counts) and feeds `SignalCollectorData` to detectors |
| Detector | `core/AnomalyDetector.java` | `detector/BinderSpamAnomalyDetector.java` | Evaluates collected data against the active rules and emits an `AnomalyReport` when a condition fires |
| Handler | `core/AnomalyHandler.java` | `handler/ProfileAnomalyHandler.java`, `handler/LogAnomalyHandler.java` | Reacts to a report -- captures a profiling trace, or writes a structured log entry |

The `BinderSpamAnomalyDetector` supports multiple rules.  It aggregates call
data across binder transactions before it decides that a process is spamming.
So a single noisy method does not produce a storm of reports.

### 58.19.4 From Report to Trace

The link back into the rest of this chapter is `ProfileAnomalyHandler`.  When a
detector raises an `AnomalyReport`, the handler asks the Profiling pipeline to
capture a trace.  The trace has the tag `TRIGGER_TYPE_ANOMALY` (value 8 in
`ProfilingTrigger`, Section 58.18.5).  That trace flows through the same
machinery as any other system-triggered profiling.  `traced` collects it, and
`trace_redactor` redacts it so only the offending process's data survives.
The trace is rate-limited and delivered to the registered listener.

A `ProfilingSessionHelper`
(`.../anomaly/handler/ProfilingSessionHelper.java`) bridges the detector's
report to a Profiling session.  It also bundles metadata that highlights the
anomaly (via the `PerfettoMetadata` utility) into the result.  As a result, the tool that
consumes the result can jump straight to the anomalous window.

The practical payoff is clear.  A privileged monitoring app can install a
binder-spam rule once.  From then on, every offending background app produces
a redacted Perfetto trace.  The trace is captured at the moment of
misbehavior.  The monitoring app does not poll, does not attach a profiler,
and does not need to know which app will misbehave.

### 58.19.5 Inspecting the Detector

The service ships a shell command handler
(`packages/modules/Profiling/anomaly-detector/service/java/com/android/os/profiling/anomaly/AnomalyDetectorShellCommandHandler.java`) and a
dumpsys hook to inspect the currently active rules.  This is the fastest
way to confirm that a controller's rules took effect:

```bash
# Show the active anomaly-detection rules
adb shell dumpsys anomaly_detector
```

| Component | Path |
|-----------|------|
| AnomalyDetectorManager (SystemApi) | `packages/modules/Profiling/anomaly-detector/framework/java/android/os/profiling/anomaly/AnomalyDetectorManager.java` |
| Rule | `packages/modules/Profiling/anomaly-detector/framework/java/android/os/profiling/anomaly/Rule.java` |
| IAnomalyDetectorService.aidl | `packages/modules/Profiling/anomaly-detector/aidl/android/os/profiling/anomaly/IAnomalyDetectorService.aidl` |
| AnomalyDetectorService | `packages/modules/Profiling/anomaly-detector/service/java/com/android/os/profiling/anomaly/AnomalyDetectorService.java` |
| BinderSpamAnomalyDetector | `packages/modules/Profiling/anomaly-detector/service/java/com/android/os/profiling/anomaly/detector/BinderSpamAnomalyDetector.java` |
| ProfileAnomalyHandler | `packages/modules/Profiling/anomaly-detector/service/java/com/android/os/profiling/anomaly/handler/ProfileAnomalyHandler.java` |
| AnomalyRules.proto | `packages/modules/Profiling/anomaly-detector/proto/com/android/server/anomaly/AnomalyRules.proto` |

### 58.19.6 Flexible Rule Engine and Treatments

Android 17 QPR2 adds a configurable AST-based rule engine behind the beta
aconfig flag `android.os.profiling.anomaly.beta.flags.anomaly_detector_rule_engine`
(`packages/modules/Profiling/anomaly-detector/flags/beta_flags.aconfig:20-26`).
Unlike `CONDITION_TYPE_BINDER_SPAM`, `Rule.CONDITION_TYPE_FLEXIBLE_RULE`
carries a UTF-8 JSON `config` byte array and a 64-bit `ruleId` across
`RuleParcel.aidl`.  `FlexibleRuleParser` (`.../detector/FlexibleRuleParser.java`)
parses that payload into internal `RuleDataSource` subscriptions and an
`AstNode` tree (`.../core/RuleDataSource.java`, `.../core/AstNode.java`).

`EvaluationNodeFactory` (`.../engine/EvaluationNodeFactory.java`) compiles
`AstNode` trees into executable `EvaluationNode` graphs covering math, logic,
relational comparisons, sliding-window aggregations, and `SystemConstantNode`
device properties.  `FlexibleRuleDetector` (`.../detector/FlexibleRuleDetector.java`)
evaluates those graphs against push/pull signals such as `StatsdAtomCollector`
(`android.profiling.statsd_atom_collector`).  `dumpsys anomaly_detector` also
prints flexible rule configurations and rule IDs.

QPR2 also adds two active treatment types on `Rule`: `ACTION_TYPE_CRASH` and
`ACTION_TYPE_KILL` (`Rule.java:75-87`).  `CrashAnomalyHandler` and
`KillAnomalyHandler` register under `anomaly_detector_rule_engine`, but
execution requires a second platform flag,
`android.app.Flags.anomalyTreatmentsPlatform()`.  When both flags are true,
they call `ActivityManagerLocal.crashApplication()` or `killApplication()` with
`ApplicationExitInfo.REASON_ANOMALY` for application UIDs.

Underneath `StatsdAtomCollector`,
`packages/modules/Profiling/anomaly-detector/service/jni/Android.bp:22-48` builds
the Rust `rust_ffi_shared` library `libanomaly_detector_service_jni`. It links
`libstatspull` and implements `StatsdWrapper` subscription registration, flush,
and removal in `statsd_ffi.rs` and
`com_android_os_profiling_anomaly_internal_StatsdWrapper.rs`.

#### Flexible rule AST evaluation and treatment pipeline

```mermaid
flowchart LR
    RULE["RuleParcel<br/>(ruleId + JSON config)"] --> PARSER["FlexibleRuleParser"]
    PARSER --> SRC["RuleDataSource<br/>(StatsdAtomCollector)"]
    PARSER --> AST["AstNode tree"]
    AST --> FACTORY["EvaluationNodeFactory<br/>(math, logic, windows)"]
    SRC --> DET["FlexibleRuleDetector"]
    FACTORY --> DET
    DET -->|"AnomalyReport"| HANDLERS["Profile / Log /<br/>Crash / Kill Handlers"]
```

## 58.20 UprobeStats: Dynamic Instrumentation

The other profiling-adjacent Mainline module that matured in Android 17 is
**UprobeStats** (`com.android.uprobestats`), in
`packages/modules/UprobeStats/`.  It provides *dynamic instrumentation*.  This
is server-configurable probing of userspace processes (notably
`system_server`).  It uses kernel **uprobes** plus **eBPF** to observe function
invocations, and it does not modify or recompile the target binary.  This is
how the platform gathers fleet-wide statistics on rare or hard-to-instrument
code paths.  In 17 it grows a binder-transaction probe and an app-facing
event-delivery API.

### 58.20.1 How a Uprobe Becomes a Statistic

A UprobeStats *task* names a target process, one or more **probes** (a BPF
program plus the function offsets to attach to), and an output sink.  The
daemon resolves the function offsets in the target binary.  It attaches the BPF
program at those addresses via a uprobe.  The BPF program writes a record to
a ring buffer each time the function is hit.  The daemon drains the ring buffer
and forwards each record either to **statsd** as an atom, or to a registered
listener.

```mermaid
graph TB
    subgraph "Configuration"
        CFG["UprobestatsConfig<br/>(config.proto: tasks, probes, targets)"]
    end

    subgraph "uprobestats daemon (Rust)"
        DAEMON["uprobestats.rs"]
        OFFS["offsets.rs<br/>(resolve symbol -> file offset)"]
        LOADER["uprobestatsbpfload<br/>(BPF loader)"]
    end

    subgraph "Kernel"
        UPROBE["uprobe at target offset"]
        BPF["BPF program + ring buffer"]
    end

    subgraph "Target Process"
        FN["Instrumented function"]
    end

    subgraph "Output"
        STATSD["statsd atom"]
        BRIDGE["UprobeStatsBridgeService<br/>-> DynamicInstrumentationEventService"]
    end

    CFG --> DAEMON
    DAEMON --> OFFS
    DAEMON --> LOADER
    LOADER --> BPF
    OFFS --> UPROBE
    FN -.->|"hit"| UPROBE
    UPROBE --> BPF
    BPF -->|"record"| DAEMON
    DAEMON --> STATSD
    DAEMON --> BRIDGE
```

The module is split across directories that mirror this flow.
`config/` defines `UprobestatsConfig` (`config.proto`).  `bpf/progs/` (and
legacy `bpf_progs/`) holds the BPF program sources.  `bpf/loader/` holds the
Rust `libbpf-rs` loader (`uprobestatsbpfload.rs`), while `bpfloader/` holds
`uprobestatsbpfload_legacy`.  `daemon/` is the Rust userspace daemon
(`daemon/uprobestats.rs`, `daemon/core/`, and `daemon/android/`).  Its README
says that this daemon holds "the majority of the logic for the module".

### 58.20.2 Android 17 and QPR2 Additions

Android 17 and QPR2 expand UprobeStats across both the Java surface and the
BPF/Rust runtime:

- **Binder-transaction probe.** `config.proto` adds `BinderTransactionFilter`
  so BPF probes capture binder interface and method calls and emit
  binder-transaction events to statsd.  This exposes the same conceptual signal
  as the anomaly detector's binder-spam rule as a configurable fleet statistic.

- **App-facing event API.** Android 17 (`CINNAMON_BUN`, SDK 37) adds the
  `dynamic_instrumentation` system service and `@SystemApi`
  `DynamicInstrumentationEventService`
  (`packages/modules/UprobeStats/framework/java/android/service/uprobestats/DynamicInstrumentationEventService.java`)
  for privileged apps.  `SEND_DYNAMIC_INSTRUMENTATION_EVENTS` guards delivery,
  while `DYNAMIC_INSTRUMENTATION` guards registration.
  `UprobeStatsBridgeServiceImpl` batches events at SDK 37+ and starts
  unconditionally in `SystemServer.java:3122-3123`.

- **Rust `libbpf-rs` loader.** In QPR2, `bpf/loader/uprobestatsbpfload.rs`
  replaces the legacy C++ loader when `RELEASE_UPROBESTATS_LIBBPF` is `true`
  (false by default in `build/release/flag_declarations/RELEASE_UPROBESTATS_LIBBPF.textproto`,
  set to `true` in `cp4a`).  It pins `.bpf` programs and maps under
  `/sys/fs/bpf/uprobestats/` with `AID_UPROBESTATS` ownership and
  `execve()`s `/system/bin/bpfloader`.

- **JIT attach-cookie filtering.** `should_filter_probe()`
  (`bpf/headers/include/uprobestats_java_helpers.h:300-323`) checks
  `bpf_get_attach_cookie(ctx)` and strips ARM64 TBI/MTE pointer tag bits using
  `UPROBE_COOKIE_ID_MASK` (`0x00FFFFFFFFFFFFFFULL`).  On JIT probes, it matches
  the cookie against the runtime `ArtMethod*` on the stack to eliminate
  cross-talk across multiplexed JIT stubs.

- **`GenericInstrumentationV2` and `AidlMethodMapping`.** Gated behind
  `com.android.uprobestats.flags.generic_instrumentation`
  (`flags/uprobestats-flags.aconfig:12-17`), `bpf/progs/GenericInstrumentationV2.c`
  extracts primitive, `String`, and array arguments directly from registers or
  ART stack frames.  `ProbeConfig.aidl_method_mapping` (`config.proto:51`) and
  `AidlMethodMapping` (`config.proto:159-164`) correlate AIDL transactions to
  extract `calling_uid`.

- **Unconditional `NfcTransceive`.** QPR2 removes the `nfc_transceive` flag.
  `NfcTransceive.c` and `com.android.nfc.NfcService$TagService.transceive` are
  now allowlisted on user builds (`daemon/core/config_resolver/guardrail.rs:14,36`).

- **Hardened error reporting.** The attach and load path returns granular
  `UprobeStatsError` codes, drains ring buffers before attachment, and
  persists ring-buffer handles to prevent duplicate events.

- **Native daemon Binder interface.** On SDK 37+, `uprobestats.rs:17,22,66-85`
  registers `BnUprobeStatsService` (`IUprobeStatsService.aidl:21-28`, defining
  `startTasks(in byte[] config)`) as the lazy `uprobestats_service`.
  `uprobestats_service_client.cpp:30-80` looks up `uprobestats_service` via
  `AServiceManager_waitForService()` and calls `startTasks()`, replacing the
  pre-37 `/data/misc/uprobestats-configs/config` file write and `ctl.start`
  fallback.

### 58.20.3 Relationship to the Other Tools

A developer does not point UprobeStats at their own app the way they use
simpleperf or Perfetto.  It is platform instrumentation.  The system configures
it, and it feeds statsd (and now privileged event listeners).  It complements
this chapter's tools at a different altitude:

| Tool | Granularity | Who drives it | Typical output |
|------|-------------|---------------|----------------|
| simpleperf / Perfetto | Sampling / tracing of a session | Developer or Profiling module | perf.data / trace file |
| UprobeStats | Exact per-call counts on chosen functions | Platform (server config) | statsd atoms / dynamic-instrumentation events |
| Anomaly detector | Continuous rule evaluation | Privileged controller | AnomalyReport -> redacted trace |

| Component | Path |
|-----------|------|
| Module README | `packages/modules/UprobeStats/README.md` |
| Architecture guide | `packages/modules/UprobeStats/ARCHITECTURE.md` |
| Config schema | `packages/modules/UprobeStats/config/config.proto` |
| Daemon (Rust) | `packages/modules/UprobeStats/daemon/uprobestats.rs` |
| Daemon AIDL | `packages/modules/UprobeStats/daemon/aidl/com/android/uprobestats/IUprobeStatsService.aidl` |
| Native client | `packages/modules/UprobeStats/lib/uprobestats_service_client.cpp` |
| BPF loader (libbpf-rs) | `packages/modules/UprobeStats/bpf/loader/uprobestatsbpfload.rs` |
| Legacy BPF loader | `packages/modules/UprobeStats/bpfloader/` |
| DynamicInstrumentationEventService (SystemApi) | `packages/modules/UprobeStats/framework/java/android/service/uprobestats/DynamicInstrumentationEventService.java` |
| Bridge service | `packages/modules/UprobeStats/service/java/com/android/uprobestats/UprobeStatsBridgeServiceImpl.java` |
| Bridge AIDL | `packages/modules/UprobeStats/service/aidl/com/android/uprobestats/IUprobeStatsBridgeService.aidl` |

---

## 58.21 dmesgd: Kernel-Log to DropBox Bridge

`dmesgd` (`system/dmesgd/`) is a small native daemon that bridges the kernel
ring buffer into the same crash-report pipeline as tombstones and ANRs.  On
startup it runs `popen("dmesg", "r")` and feeds each line into a `DmesgParser`
(`system/dmesgd/dmesg_parser.h`).  The parser recognizes kernel `WARNING`/`ERROR`
stanzas, strips sensitive data such as 64-bit addresses, and assembles a
per-fault report with a title and type.

When a report is ready, `dmesgd` posts it to `DropBoxManager`
(`system/dmesgd/dmesgd.cpp` includes `<android/os/DropBoxManager.h>` and calls
`addText()`) under a tag such as `SYSTEM_<type>_ERROR_REPORT`.  This is the tag
space that `dumpstate` scrapes when building a bugreport (Section 58.8).  To
avoid duplicates across boots, it records report titles in
`/data/misc/dmesgd/sent_reports.txt` and caps reports per run.  In Android 17
QPR2, `system/dmesgd/` adds a Rust rewrite (`dmesgd.rs`, `dmesg_parser.rs`)
gated by `RELEASE_DMESGD_RUST_BACKEND` (`false` by default in
`build/release/flag_declarations/RELEASE_DMESGD_RUST_BACKEND.textproto`,
enabled in `trunk_staging`).  Chapter 5 covers the kernel `dmesg` ring buffer
and `pstore` persistence across reboots.

## 58.22 liburingutils: io_uring Socket Helper

`liburingutils` (`system/liburingutils/`) is a thin wrapper around the external
`liburing` library.  It exposes a single helper class, `IOUringSocketHandler`
(`system/liburingutils/include/IOUringSocketHandler/IOUringSocketHandler.h`).
The class receives datagrams from a socket through io_uring's multishot
`recvmsg`.  This is the class `logd`'s `LogListener` holds in its
`uring_listener_` member (Section 58.2.5) to ingest log records at high
throughput.  The `statsd` APEX also packages `liburingutils`
(`system/liburingutils/Android.bp`), and in QPR2 `statsd` activates its
`io_uring` socket listener unconditionally on API 37+ when the kernel supports
it.

---

## 58.23 Traceur Trace Categories and Capture Updates

Traceur (`packages/apps/Traceur/`), the system tracing UI, adds two toggleable
Perfetto categories in Android 17, both defined in
`packages/apps/Traceur/src_common/com/android/traceur/PerfettoUtils.java` with
user-visible labels in `TraceUtils.java`.  The `wattson` category ("Wattson
power estimation") feeds the on-device power model via `linux.sys_stats`
cpufreq/cpuidle sampling and `linux.ftrace` power, scheduler, and `cpuhp/*`
hotplug tracepoints.  The `mq` category ("messagequeue tracing") enables a
`track_event` data source scoped to `mq` to capture Looper and `MessageQueue`
dispatch.

Android 17 QPR2 updates Traceur's Perfetto config builder and capture options:

- **Direct `TraceConfig` protos.** Behind `com.android.traceur.flags.use_trace_config_protos`
  (`packages/apps/Traceur/flags.aconfig`), `PerfettoUtils.java` constructs
  `TraceConfig` protobuf objects directly rather than building textproto
  strings (`PerfettoUtils.java:168,202-235`).

- **Centralized memory budget.** `packages/apps/Traceur/Android.bp:26` includes
  `:Traceur-budget-manifest` so Traceur participates in the platform's
  `MemoryBudgetManager` limits (`frameworks/native/include/android/memory_budget_manager.h`).

- **Default metadata and `buddyinfo`.** `PerfettoUtils.java:280-293` appends the
  `android.aflags` data source to every trace.  `sys_stats` enables
  `buddyinfo_period_ms: 1000` (`PerfettoUtils.java:1067,1347`), and Winscope
  input tracing adds a higher-detail `TRACE_LEVEL_COMPLETE` evdev mode when
  explicitly requested (`PerfettoUtils.java:1446-1452`).

- **Opt-in display video recording.** A "Record display video" preference
  (`res/xml/main.xml:52-54`, gated by `debug.video_tracing_allowed` in
  `TraceService.java:47-48`) records `android.display.video` into a dedicated
  `display_video` buffer (`PerfettoUtils.java:101-103`).

---

## 58.24 DeviceDiagnostics: On-Device Hardware Health

The tools so far in this chapter inspect software state. DeviceDiagnostics
(`packages/apps/DeviceDiagnostics/`, package `com.android.devicediagnostics`)
inspects the hardware itself. It is the app behind **System > Reset options >
Device Diagnostics**. A Settings preference launches its `MainActivity`. From
there the user runs component checks and produces a signed report of the
device's physical condition.

The app is for refurbishment and trade-in. It answers "is this screen, battery,
and storage still good, and is this the device it claims to be". It does not
answer "why is this app slow."

### 58.24.1 Two Entry Paths

`MainActivity` (a `CollapsingToolbarBaseActivity` rendering
`res/xml/preferences_main.xml`) offers two top-level paths:

- **Component health** (`DiagnosticsActivity`, `diagnostics_landing.xml`) runs
  on-device checks.  It has a manual **screen test** and **touch test**.  The
  `evaluated/ScreenTest*` and `TouchTest*` activities walk the user through
  full-screen patterns and a touch grid.  It also has read-only **Battery** and
  **Storage** detail screens (`BatteryActivity`, `StorageActivity`).
- **Evaluation mode** (`EvaluationModeActivity`) is the attested, two-device
  flow used when a device is graded for trade-in. It pairs over Bluetooth and
  exchanges QR codes between the device under test and a trusted verifier
  device (the `trusted/` activities). It is only offered when Bluetooth is
  enabled.

### 58.24.2 The DeviceReport and Key Attestation

The app collects the hardware facts.  The helpers in
`DeviceDiagnosticsLib/src/main/java/com/android/devicediagnostics/evaluated/`
(battery, storage, camera, hinge, sensor, screen, lock, product) gather them
into a single
`DeviceReport` protobuf defined in
`DeviceDiagnosticsLib/src/main/proto/diagnostics.proto`. The report carries
fields a buyer cares about. These are battery `cycle_count` and `state_of_health`,
storage `useful_lifetime_remaining`, hinge fold counts, moisture-intrusion
sensor state, factory-reset-protection status, and the screen/touch test
results.

To make the report trustworthy, it embeds a **key attestation** certificate
chain from the device's keystore. `AttestationController` sends the attestation
record (with a caller-supplied challenge) to a verifier that parses it as a
`ParsedAttestationRecord` and validates the chain over the network. A
self-check may soft-fail the network step, but a graded device must verify.
This is what lets a remote party trust that the report came from genuine,
non-rooted hardware rather than a spoofing app.

```mermaid
graph TB
    MAIN["MainActivity<br/>(preferences_main)"]
    DIAG["DiagnosticsActivity<br/>(component health)"]
    EVAL["EvaluationModeActivity<br/>(trade-in / trusted)"]
    TESTS["evaluated/* tests<br/>(screen, touch, battery,<br/>storage, sensors, hinge)"]
    REPORT["DeviceReport protobuf<br/>(diagnostics.proto)"]
    ATT["AttestationController<br/>(key attestation + verify)"]
    CP["Content providers<br/>(GetStatus / Evaluate / TradeInMode)"]

    MAIN --> DIAG
    MAIN --> EVAL
    DIAG --> TESTS
    EVAL --> TESTS
    TESTS --> REPORT
    REPORT --> ATT
    REPORT --> CP
```

### 58.24.3 Trade-In Mode and Privileged Surfaces

Three exported content providers expose the report and the trade-in workflow to
privileged callers rather than to ordinary apps. `GetStatusContentProvider`
returns the assembled `DeviceReport` as a single-row cursor, rendered to JSON by
`DeviceReportJsonFormatter`, and is guarded by `READ_PRIVILEGED_PHONE_STATE`.
`EvaluateContentProvider` and `TradeInModeTestingContentProvider` drive the
evaluation flow and are guarded by the `ENTER_TRADE_IN_MODE` permission.

Trade-in mode itself lives in the separate `tradeinmode/` component. The
component has a `tradeinmode` Java command-line tool (a `java_binary` whose
`main_class` is `com.android.devicediagnostics.commands.Commands`) plus an
`AttestationCli`. Both are keyed off the `persist.adb.tradeinmode` system
property.

The shipped `tradeinmode.rc` does not launch that command. It gates `adbd` on
the property. It stops `adbd` when `persist.adb.tradeinmode` is `-1` on a
non-debuggable build, so the device cannot fall back to a normal shell.

This mechanism lets a device be placed into a restricted state. In this state,
a kiosk or partner can read the attested diagnostic report over adb. The device
does not need to be unlocked. The bulk of
the UI and collection logic is built as a reusable `DeviceDiagnosticsLib`
Android library, with `app/` and `tradeinmode/` as the shipping artifacts.

| Component | Path |
|-----------|------|
| App entry / landing | `packages/apps/DeviceDiagnostics/DeviceDiagnosticsLib/src/main/java/com/android/devicediagnostics/MainActivity.kt` |
| Component-health landing | `.../DiagnosticsActivity.kt`, `res/xml/diagnostics_landing.xml` |
| Hardware collectors | `.../evaluated/` (BatteryUtilities, StorageUtilities, CameraUtilities, HingeUtilities, SensorUtilities, ScreenUtilities, LockUtilities) |
| Report schema | `.../proto/diagnostics.proto` |
| Attestation | `.../AttestationController.kt`, `.../trusted/` |
| Privileged providers | `.../GetStatusContentProvider.kt`, `.../EvaluateContentProvider.kt`, `.../TradeInModeTestingContentProvider.kt` |
| Trade-in command | `packages/apps/DeviceDiagnostics/tradeinmode/` |

---

## 58.25 StatsD: Platform Telemetry and Journey Metrics

`StatsD` (`packages/modules/StatsD/`) is Android's on-device telemetry daemon.
It ingests pushed atoms from `libstatssocket` and `StatsEvent`, evaluates
metric producers against `StatsdConfig`, and emits aggregated reports.
Android 17 QPR2 updates its socket ingestion, adds Critical User Journey
tracking, and offloads pull and state work off the main lock.

### 58.25.1 Unconditional `io_uring` Ingestion on API 37+

QPR2 removes the runtime check for `use_iouring_socket_listener` (still
declared in `packages/modules/StatsD/flags/statsd_flags.aconfig:33-37`).  In
`packages/modules/StatsD/statsd/src/main.cpp:49-50,113-122`, `statsd` checks
`IOUringSocketHandler::IsIouringSupported()` unconditionally on API level 37+
and instantiates `StatsSocketListenerIoUring` when supported, falling back to
`StatsSocketListener` on older kernels.

### 58.25.2 `JourneyMetricProducer`: Multi-Step CUJ Tracking

`JourneyMetricProducer` (`statsd/src/metrics/JourneyMetricProducer.h`) tracks
multi-step Critical User Journeys across pushed atoms (`JourneyMetric` in
`statsd/src/statsd_config.proto:595-633`).  A `JourneyStartEvent` defines a
`join_key` and optional `uid_fields`.  `JourneyLinkedEvent` entries map `end`
and `intermediary` events back to that start session.  They also support
`and_required_groups` (up to 64 groups) and `excluded_events`.

Guardrails bound memory and lifetime per metric.  `time_out_ms` defaults to 10 minutes
(`600000` ms), and `max_active_journeys` defaults to `800`.
`max_events_per_journey` defaults to `100` (clamped between `2` and `1000`).

#### JourneyMetric event correlation and terminal states

```mermaid
flowchart TB
    START["JourneyStartEvent<br/>(join_key + uid_fields)"] --> ACTIVE["Active Journey<br/>(max 800 active, 100 events)"]
    ACTIVE -->|"intermediary /<br/>and_required_groups"| ACTIVE
    ACTIVE -->|"end + all required"| OK["SUCCESS"]
    ACTIVE -->|"time_out_ms elapsed"| TO["TIME_OUT"]
    ACTIVE -->|"missing required at end"| MISS["INVALID_MISSING_REQUIRED"]
    ACTIVE -->|"excluded_events matched"| EXCL["INVALID_CONTAINING_EXCLUDED"]
```

### 58.25.3 `AsyncTaskQueue`, Suspend Awareness, and Timestamp Overrides

- **`AsyncTaskQueue` lock offload.** `AsyncTaskQueue`
  (`statsd/src/async/AsyncTaskQueue.h`) uses a single-reader FIFO queue to run
  pulled-metric alarms and `onStateChanged` tasks asynchronously when
  `com.android.os.statsd.flags.async_pulls` is enabled.  Under that flag,
  `OnConfigUpdated()` (`StatsLogProcessor.cpp:649-664`) delegates to
  `OnConfigUpdatedAsync()` (lines 666-677), which holds `mMetricsMutex` while
  calling `pushSynchronous()`.  Report dumps (`StatsLogProcessor.cpp:855-860`)
  call `waitForAsyncQueueAndDumpReport()` (lines 872-896), which does not hold
  `mMetricsMutex` across `pushSynchronous()`.  Inside that queued task,
  `onDumpReport(..., ProtoOutputStream*)` (lines 786-792) acquires
  `mMetricsMutex`.

- **Suspend and wakeup awareness.** `SuspendCallback`
  (`statsd/src/suspend/SuspendCallback.h`) registers with `"suspend_control"`
  (`StatsService.cpp:1235-1248`) and records wakeups in
  `StatsdStats::noteSystemWakeup()`, exposing wakeup counts and sleep
  histograms in `dumpsys stats`.

- **Backfilled atom timestamps.** `AStatsEvent_setTimestampNanos()`
  (`lib/libstatssocket/include/stats_event.h:122`, `__INTRODUCED_IN(38)`) and
  `StatsEvent.Builder.setTimestampNanos()`
  (`framework/java/android/util/StatsEvent.java:363-371`, gated by
  `stats_event_overwrite_timestamp`) let ambient or MCU callers supply
  `CLOCK_BOOTTIME` nanosecond timestamps while ignoring future timestamps.

### 58.25.4 Overflow Triggers, System Pullers, and Vendor Pulled Atoms

- **Queue-overflow Perfetto triggers.** In
  `packages/modules/StatsD/statsd/src/logd/LogEventQueue.cpp:45-46,73-78`, when
  `trigger_perfetto` (`statsd_flags.aconfig:40-44`, enabled in `cp3a`) is active
  and queued events exceed `40000`, `sQueueOverflowTrigger` fires
  `android.os.statsd.queue-overflow`. `TriggerPerfetto.cpp:53` forks and runs
  `/system/bin/trigger_perfetto` with rate-limited cooldowns. Companion flags in
  `statsd_flags.aconfig:46-61` include `add_build_id_before_reboot` (enabled in
  `cp3a`) and `use_wait_for` (`BaseQueue.h:73`).

- **System-server atom pullers.** `frameworks/base/services/core/java/com/android/server/stats/stats_flags.aconfig:20-31`
  gates two pullers in `StatsPullAtomService.java:495-499`:
  `add_webview_pin_quota_puller` (`cp3a`, lines `1103-1105,5538-5546`)
  registers `FrameworkStatsLog.WEBVIEW_PIN_QUOTA`, and
  `add_keystore_per_uid_puller` (`cp4a`, lines `4969-4982`) registers four
  `KEYSTORE2_*` per-UID and latency pullers.

- **`IStats` HAL vendor pulled-atom callbacks.**
  `frameworks/hardware/interfaces/stats/aidl/android/frameworks/stats/IStats.aidl:18,45-56`
  adds `oneway void setPullAtomCallback()` (requiring
  `REGISTER_STATS_PULL_ATOM`) and `clearPullAtomCallback()`. Vendor pullers
  implement `@VintfStability` `IVendorPullAtomCallback`
  (`IVendorPullAtomCallback.aidl:26-31`, `onPullAtom(int atomTag, IVendorPullAtomResultReceiver resultReceiver)`)
  and return results asynchronously via `IVendorPullAtomResultReceiver.pullFinished()`
  (`IVendorPullAtomResultReceiver.aidl:26-31`). `StatsAidl.cpp:195-289` gates
  both endpoints behind `vendor_pulled_atoms_enabled`
  (`stats_hal_flags.aconfig:4-9`, enabled in `trunk_staging`) and delegates
  pulls through `AStatsManager_setPullAtomCallback()`.

### 58.25.5 Client Libraries in `system/core/libstats/`

While `libstatssocket` and `libstatspull` ship inside the StatsD APEX
(`packages/modules/StatsD/lib/libstatssocket/`, `libstatspull/`),
`system/core/libstats/` provides platform client bridges for early boot,
bootstrap processes, and simple counters:

- **Lazy APEX loaders (`libstatssocket_lazy`, `libstatspull_lazy`)**:
  `system/core/libstats/socket_lazy/libstatssocket_lazy.cpp:31-91` and
  `pull_lazy/libstatspull_lazy.cpp:28-89` bind symbols from `libstatssocket.so`
  and `libstatspull.so` via `dlopen()` and `dlsym()` on demand. Early daemons
  such as `bootanimation`, `surfaceflinger`, and `lmkd` start before the StatsD
  APEX mounts, and callers check `android::statssocket::lazy::IsAvailable()`
  (`statssocket_lazy.h:23`) before logging.

- **Early-boot atom proxy (`StatsBootstrap` / `libstatsbootstrap`)**: Generated
  by `stats-log-api-gen` (`frameworks/proto_logging/stats/stats_log_api_gen/native_writer.cpp:495`)
  for bootstrap-namespace native processes,
  `StatsBootstrapAtomClient::reportBootstrapAtom()`
  (`system/core/libstats/bootstrap/StatsBootstrapAtomClient.cpp:26-33`) queries
  the `"statsbootstrap"` binder service (`IStatsBootstrapAtomService`,
  `frameworks/base/core/java/android/os/IStatsBootstrapAtomService.aidl:27`)
  without blocking (`BootstrapClientInternal.cpp:30-53`). Once `system_server`
  starts, `StatsBootstrapAtomService`
  (`frameworks/base/services/core/java/com/android/server/stats/bootstrap/StatsBootstrapAtomService.java:34-114`)
  validates atom IDs and calling UIDs before forwarding to `StatsLog`. This lets
  early native processes report atoms before `statsd` is directly reachable.

- **`expresslog`**: `system/core/libstats/expresslog/Counter.cpp:26-34` and
  `Histogram.cpp:29-78` expose `Counter` and `Histogram`, hashing metric names
  with `farmhash::Fingerprint64()` into `EXPRESS_EVENT_REPORTED` and
  `EXPRESS_HISTOGRAM_SAMPLE_REPORTED` atoms. Both headers (`Counter.h:26-32`,
  `Histogram.h:68-84`) mark the API `[[deprecated]]` in favor of
  `stats-log-api-gen`.

---

## 58.26 Try It: Debug a Real Performance Issue

This section walks through a complete debugging workflow for a realistic
performance problem.  An application exhibits jank (dropped frames)
during list scrolling.

### 58.26.1 Problem Statement

A user reports that a RecyclerView-based application stutters when scrolling
quickly.  The app displays a list of items with images and text.  The
stutter is reproducible on a Pixel device.

### 58.26.2 Step 1: Confirm the Problem with gfxinfo

```bash
# Reset frame stats
adb shell dumpsys gfxinfo com.example.myapp reset

# Reproduce the scroll gesture

# Collect frame timing data
adb shell dumpsys gfxinfo com.example.myapp
```

**Expected output (excerpt):**

```
Total frames rendered: 523
Janky frames: 87 (16.63%)
50th percentile: 8ms
90th percentile: 22ms
95th percentile: 35ms
99th percentile: 52ms

HISTOGRAM:
  5ms=234  6ms=89  7ms=45  8ms=32  ...  32ms=15  64ms=5
```

The 16.63% jank rate confirms the problem.  For smooth 60fps scrolling,
frame rendering must complete within 16.67ms.

### 58.26.3 Step 2: Capture a Perfetto System Trace

```bash
# Create trace config
cat > /tmp/scroll_trace.pbtxt << 'EOF'
buffers {
    size_kb: 131072
    fill_policy: RING_BUFFER
}
data_sources {
    config {
        name: "linux.ftrace"
        ftrace_config {
            ftrace_events: "sched/sched_switch"
            ftrace_events: "sched/sched_waking"
            ftrace_events: "sched/sched_blocked_reason"
            ftrace_events: "power/cpu_frequency"
            ftrace_events: "power/cpu_idle"
            atrace_categories: "gfx"
            atrace_categories: "view"
            atrace_categories: "wm"
            atrace_categories: "am"
            atrace_categories: "input"
            atrace_categories: "res"
            atrace_categories: "dalvik"
            atrace_apps: "com.example.myapp"
        }
    }
}
data_sources {
    config {
        name: "linux.process_stats"
        process_stats_config {
            scan_all_processes_on_start: true
            proc_stats_poll_ms: 100
        }
    }
}
duration_ms: 15000
EOF

# Push config and start trace
adb push /tmp/scroll_trace.pbtxt /data/local/tmp/
adb shell perfetto -c /data/local/tmp/scroll_trace.pbtxt \
    -o /data/misc/perfetto-traces/scroll_trace.perfetto-trace &

# Reproduce the scroll gesture during the 15-second window
# ...

# Pull the trace
adb pull /data/misc/perfetto-traces/scroll_trace.perfetto-trace .
```

### 58.26.4 Step 3: Analyze in Perfetto UI

Open the trace in `ui.perfetto.dev` or Perfetto embedded in Android Studio.

**What to look for:**

```mermaid
flowchart TD
    A["Open trace in Perfetto UI"] --> B["Find the app's main thread"]
    B --> C["Locate long frames (>16ms)"]
    C --> D{"What's the main thread doing?"}

    D -- "Long slice in Choreographer#doFrame" --> E["Check sub-slices"]
    E --> F{"Which phase is slow?"}
    F -- "input" --> G["Input handling is slow"]
    F -- "animation" --> H["Animation callback is slow"]
    F -- "traversal (measure/layout/draw)" --> I["View hierarchy work"]
    F -- "RenderThread > draw" --> J["GPU-bound rendering"]

    D -- "Blocked on binder" --> K["Check which service<br/>is blocking"]
    D -- "Blocked on lock" --> L["Contention with<br/>background thread"]
    D -- "GC pause" --> M["Memory pressure"]

    I --> N["Check onBindViewHolder duration"]
    N --> O{"Why is bind slow?"}
    O -- "Image loading" --> P["Load images asynchronously"]
    O -- "Layout inflation" --> Q["Use ViewHolder pattern correctly"]
    O -- "Complex layout" --> R["Simplify layout hierarchy"]
```

### 58.26.5 Step 4: CPU Profile the Hot Path

The Perfetto trace shows that `onBindViewHolder` is taking 25ms on some
frames.  Let us use simpleperf to understand why:

```bash
# Record with call graph while scrolling
adb shell simpleperf record \
    --app com.example.myapp \
    --call-graph dwarf \
    --duration 10 \
    -o /data/local/tmp/perf.data

# Pull and report
adb pull /data/local/tmp/perf.data .
simpleperf report -i perf.data -g --sort comm,dso,symbol
```

**Sample output:**

```
Overhead  Command     Shared Object       Symbol
35.2%     RenderThread libhwui.so         SkImage::makeTextureImage()
22.1%     main        libjpeg-turbo.so   jpeg_decompress()
18.3%     main        libmyapp.so        ImageLoader::decode()
 8.7%     main        libart.so          art::gc::Heap::ConcurrentCopying
 5.2%     main        libc.so            memcpy
```

The CPU profile reveals that JPEG decompression (`jpeg_decompress()`) is
happening synchronously on the main thread during view binding.

### 58.26.6 Step 5: Check for Memory Issues

The GC activity in the trace suggests memory pressure.  Let us profile
allocations:

```bash
# Use heapprofd to track allocations during scrolling
cat > /tmp/heap_config.pbtxt << 'EOF'
buffers { size_kb: 65536 }
data_sources {
    config {
        name: "android.heapprofd"
        heapprofd_config {
            sampling_interval_bytes: 4096
            process_cmdline: "com.example.myapp"
            shmem_size_bytes: 8388608
        }
    }
}
duration_ms: 10000
EOF

adb push /tmp/heap_config.pbtxt /data/local/tmp/
adb shell perfetto -c /data/local/tmp/heap_config.pbtxt \
    -o /data/misc/perfetto-traces/heap.perfetto-trace

# Reproduce scrolling

adb pull /data/misc/perfetto-traces/heap.perfetto-trace .
```

Analyze with trace_processor:

```sql
SELECT
    SUM(hpa.size) as total_bytes,
    COUNT(*) as alloc_count,
    spf.name as frame_name
FROM heap_profile_allocation hpa
JOIN stack_profile_callsite spc ON hpa.callsite_id = spc.id
JOIN stack_profile_frame spf ON spc.frame_id = spf.id
WHERE hpa.size > 0
GROUP BY spf.name
ORDER BY total_bytes DESC
LIMIT 10;
```

**Expected finding**: Large allocations from bitmap decoding during each
scroll event.

### 58.26.7 Step 6: Verify with dumpsys meminfo

```bash
# Before scrolling
adb shell dumpsys meminfo com.example.myapp > meminfo_before.txt

# Scroll vigorously for 30 seconds

# After scrolling
adb shell dumpsys meminfo com.example.myapp > meminfo_after.txt

# Compare
diff meminfo_before.txt meminfo_after.txt
```

**Key metrics to compare:**

```
                   Before    After     Delta
Java Heap:          12,345    18,567    +6,222 KB
Native Heap:        8,901     15,432    +6,531 KB
Graphics:           4,567     4,567         0 KB
Total PSS:         35,678    48,321   +12,643 KB
```

The significant growth in both Java and Native heap during scrolling
confirms that the app decodes images and does not cache them properly.

### 58.26.8 Step 7: Root Cause and Fix

The debugging workflow reveals:

1. **Root cause**: The app decodes images from JPEG on the main thread
   during `onBindViewHolder`, and it uses no image cache.

2. **Contributing factors**:
   - Each scroll event triggers new decode operations.
   - Decoded bitmaps are not cached, causing repeated allocation/GC cycles.
   - The GC pauses compound the rendering latency.

#### Fix strategy

```mermaid
flowchart LR
    A["Current: Sync decode on main thread"]
    B["Fix 1: Async decode on background thread"]
    C["Fix 2: Add LRU image cache"]
    D["Fix 3: Use thumbnail for scroll, full res on stop"]
    E["Result: <2ms bind time, 0% jank"]

    A --> B
    B --> C
    C --> D
    D --> E
```

### 58.26.9 Step 8: Verify the Fix

After implementing the fix, re-run the same measurements:

```bash
# Re-collect gfxinfo
adb shell dumpsys gfxinfo com.example.myapp reset
# Scroll...
adb shell dumpsys gfxinfo com.example.myapp

# Expected:
# Total frames rendered: 510
# Janky frames: 3 (0.59%)
# 90th percentile: 10ms
```

```bash
# Re-run Perfetto trace to confirm
adb shell perfetto -c /data/local/tmp/scroll_trace.pbtxt \
    -o /data/misc/perfetto-traces/scroll_fixed.perfetto-trace
```

The Perfetto trace should show:

- `onBindViewHolder` completing in < 2ms
- No GC pauses during scroll
- Smooth Choreographer frame cadence

### 58.26.10 Debugging Checklist

Use this checklist when debugging performance issues:

```
[ ] Identify symptom (jank, ANR, slow startup, memory growth)
[ ] Quantify with dumpsys gfxinfo / Perfetto metrics
[ ] Capture system trace (Perfetto) to identify which thread/phase is slow
[ ] CPU profile (simpleperf) the hot functions
[ ] Memory profile (heapprofd) if GC or allocation-related
[ ] Check service state (dumpsys) for relevant subsystems
[ ] Identify root cause
[ ] Implement fix
[ ] Re-measure to verify improvement
[ ] Document findings
```

---

## Summary

Android's debugging and profiling toolkit is comprehensive and deeply
integrated with the platform.  The key takeaways from this chapter:

1. **logd** (`system/logging/logd/`) provides the foundational logging
   infrastructure.  Its `LogBuffer` abstraction, per-UID statistics, and
   pruning algorithms make sure that log data is both available and bounded.
   The `LogListener` class uses io_uring for high-throughput ingestion, while
   `LogReaderThread` provides per-client filtering and tail support.

2. **Perfetto** (`external/perfetto/`) is the system-wide tracing platform.
   Its producer-consumer architecture with shared memory buffers enables
   low-overhead collection from dozens of data sources.  The SQL-based
   `trace_processor` provides powerful analysis capabilities, and the web UI
   makes traces visually accessible.

3. **simpleperf** (`system/extras/simpleperf/`) uses the kernel's
   `perf_events` subsystem for CPU profiling with hardware counter support,
   call graphs via DWARF unwinding, and JIT-aware symbol resolution.

4. **heapprofd** (`external/perfetto/src/profiling/memory/`) uses Poisson
   sampling of malloc/free calls with shared-memory transport to Perfetto for
   low-overhead native heap profiling.

5. **dumpsys** (`frameworks/native/cmds/dumpsys/`) provides uniform access
   to every registered Binder service's diagnostic state, with priority
   filtering, timeout protection, and proto output support.

6. **Winscope** (`development/tools/winscope/`) captures time-series
   snapshots of WindowManager and SurfaceFlinger state for debugging
   window hierarchy and transition issues.

7. **bugreport/dumpstate** (`frameworks/native/cmds/dumpstate/`) aggregates
   all the above into a single ZIP file for offline analysis, using parallel
   dump collection and progress tracking.

8. **debuggerd/tombstoned** (`system/core/debuggerd/`) provides automatic
   crash dump generation on top of `libunwindstack`
   (`system/unwinding/libunwindstack/`). It captures registers via ptrace and
   unwinds ELF, DWARF, JIT, and DEX stacks. It also takes VM process
   snapshots and integrates with GWP-ASan and Scudo for memory error diagnosis.
   Tombstones now also record the crashing process's parent pid (`ppid`,
   `system/core/debuggerd/proto/tombstone.proto`).

9. **The Profiling Mainline module** (`packages/modules/Profiling/`) wraps
   Perfetto, heapprofd, and simpleperf behind a safe, rate-limited app API and
   delivers redacted results.  Android 17 provides twelve trigger types and
   unconditional result-delivery acknowledgement, plus `AnomalyDetectorService`
   on by default.  QPR2 adds the flag-gated `FlexibleRuleDetector` AST engine
   and `ACTION_TYPE_CRASH` / `ACTION_TYPE_KILL` treatments.

    **UprobeStats** (`packages/modules/UprobeStats/`) sits alongside it for
    server-configured uprobe + eBPF instrumentation.  In Android 17 and QPR2,
    it adds the binder-transaction probe, `dynamic_instrumentation`, the
    `libbpf-rs` loader (`RELEASE_UPROBESTATS_LIBBPF`), JIT attach-cookie
    filtering, `GenericInstrumentationV2`, and unconditional `NfcTransceive`.

10. **StatsD** (`packages/modules/StatsD/`) anchors platform telemetry with
    unconditional `io_uring` socket ingestion on API 37+,
    `JourneyMetricProducer` CUJ tracking, `AsyncTaskQueue` pull offload,
    `SuspendCallback` wakeup tracking, and `setTimestampNanos()` overrides.

The tools are designed to work together:

- Use logcat and bugreport for triage.
- Use Perfetto for temporal analysis.
- Use simpleperf for CPU profiling.
- Use heapprofd for memory profiling.
- Use dumpsys for service state inspection.
- Use tombstones for crash investigation.
- Use the Profiling module (with its anomaly detector) for safe, automatic,
  production-grade capture.

It is essential for any Android platform engineer to master this toolkit.

