# Chapter 8: Memory Management

Memory management is arguably the single most critical subsystem in a mobile operating system.
Android devices operate under severe physical constraints. A flagship phone may have 8--16 GB of
RAM, yet users routinely have dozens of apps installed and expect instant switching between them.
This chapter dissects how AOSP orchestrates memory from the hardware page tables all the way up to
the Java `onTrimMemory()` callbacks that developers interact with.

We trace the path through these parts: the
Linux kernel's virtual memory subsystem, the userspace Low Memory Killer Daemon (lmkd), and
cgroup accounting. The path also covers compressed swap (zRAM), graphics buffer allocation
(ION/DMA-BUF), anonymous shared memory (ashmem/memfd), and profiling tools. Last, we look at the
security-oriented memory hardening features that protect against exploitation.

Android 17 reshapes the lower half of this stack. ZRAM management moves out of `system_server` and
the boot-time `swapon_all` path into a dedicated native Rust daemon, the Memory Management Daemon
(`mmd`, `system/memory/mmd/`). This daemon also introduces per-process ZRAM writeback and prefetch.

A companion daemon, the Process Memory Guardian (`pmgd`, `system/memory/guardian/`), adds per-process
memory enforcement alongside lmkd's system-wide kills. Section 8.10 covers `mmd` in depth and
cross-references Chapter 29, where `pmgd` is documented as part of the power and process-lifecycle
story. In Android 17 QPR2 (SDK 37.2), `ActivityManagerService` also expands `MemoryLimiter`
(Section 8.12) into a full cgroup v2 and manifest memory-budget enforcer. It pairs this service
with preview native `AMemoryBudgetManager` NDK APIs.

The platform is also in the middle of a 4 KB to 16 KB page-size transition. Section 8.11
explains how a larger page size ripples through the memory subsystem. Chapter 7 covers the bionic
linker side of the same migration.

Every section references real source files rooted at the AOSP tree. When a path such as
`system/memory/lmkd/lmkd.cpp` appears, it is relative to the AOSP checkout root.

---

## 8.1 Memory Architecture

### 8.1.1 Virtual Memory Fundamentals

Android runs on the Linux kernel, which provides each process with its own virtual address space.
On a 64-bit ARM device (AArch64), the kernel typically uses a 39-bit or 48-bit virtual address
space. This gives each process up to 256 TB of addressable memory, vastly more than any physical
device will ever contain. The Memory Management Unit (MMU) in the CPU translates virtual addresses
to physical frame numbers through multi-level page tables.

```
Virtual Address (48-bit example)
+--------+--------+--------+--------+-----------+
| L0 idx | L1 idx | L2 idx | L3 idx | Page Offs |
| (9 bit)| (9 bit)| (9 bit)| (9 bit)| (12 bit)  |
+--------+--------+--------+--------+-----------+
         |
         v
    Page Table Walk (4 levels on AArch64)
         |
         v
    Physical Frame Number + Offset = Physical Address
```

Key concepts for Android developers and platform engineers:

| Concept | Description |
|---|---|
| **Page** | The smallest unit of memory management; historically 4 KB on ARM64, with Android 17 driving a transition to 16 KB pages (see Section 8.11) |
| **Page Table** | Hierarchical structure mapping virtual to physical addresses |
| **TLB** | Translation Lookaside Buffer -- hardware cache of recent translations |
| **Page Fault** | CPU exception when a virtual address has no valid mapping |
| **Demand Paging** | Pages are not allocated until first access (minor fault) or loaded from backing store (major fault) |
| **Copy-on-Write (CoW)** | Shared pages are duplicated only when one process writes to them -- critical for `fork()` and Zygote |

### 8.1.2 Process Address Space Layout

Every Android process inherits its initial address space from Zygote via `fork()`. The general
layout on a 64-bit device follows this pattern:

```mermaid
graph TD
    subgraph "Process Virtual Address Space (64-bit)"
        A["0x0000000000000000<br/>NULL page (unmapped)"]
        B["Program text (.text)<br/>Executable code"]
        C["Read-only data (.rodata)"]
        D["Initialized data (.data, .bss)"]
        E["Heap (brk/sbrk)<br/>grows upward"]
        F["Memory-mapped regions (mmap)<br/>shared libraries, file mappings,<br/>anonymous mappings"]
        G["Thread stacks<br/>(each ~1 MB default)"]
        H["[stack] - main thread stack<br/>grows downward"]
        I["0x0000007fffffffff<br/>User space limit (39-bit VA)"]
        J["--- Kernel / User boundary ---"]
        K["0xffffff8000000000<br/>Kernel virtual address space"]
    end

    A --> B --> C --> D --> E --> F --> G --> H --> I --> J --> K

    style A fill:#ff6666,color:#000
    style J fill:#ffcc00,color:#000
    style K fill:#66aaff,color:#000
```

Within this layout, Android adds several specialized regions:

- **Dalvik/ART Heap**: The managed heap for Java/Kotlin objects, located within mmap regions. ART
  uses `mmap(MAP_ANONYMOUS)` to create the large object space, non-moving space, and other GC
  spaces.
- **JIT Code Cache**: ART's JIT compiler allocates executable memory via `mmap(PROT_READ |
  PROT_EXEC)` for compiled methods.
- **Ashmem / memfd Regions**: Shared memory segments used for Binder transactions, graphics
  buffers, and inter-process data sharing.
- **Stack Guard Pages**: Each thread's stack is bounded by unmapped guard pages to catch stack
  overflows.

### 8.1.3 Kernel vs. Userspace Memory

The kernel reserves the upper portion of the virtual address space for its own use. Userspace
processes cannot access kernel memory (enforced by the MMU). This separation is fundamental to
system stability -- a buggy app cannot corrupt kernel data structures.

The kernel's memory is divided into:

| Region | Purpose |
|---|---|
| **Linear mapping** | Direct mapping of all physical RAM (identity-mapped with offset) |
| **vmalloc area** | Virtually contiguous but physically scattered allocations |
| **Module space** | Loadable kernel modules |
| **fixmap** | Compile-time fixed virtual addresses for special hardware |
| **PCI I/O space** | Memory-mapped I/O for peripheral devices |

Android's kernel configuration adds several important memory-related features:

```
# Typical Android kernel config excerpts
CONFIG_ZRAM=y                    # Compressed swap in RAM
CONFIG_MEMCG=y                   # Memory cgroup support
CONFIG_PSI=y                     # Pressure Stall Information
CONFIG_TRANSPARENT_HUGEPAGE=y    # THP for reduced TLB misses
CONFIG_KSM=y                     # Kernel Same-page Merging (optional)
CONFIG_KASAN=y                   # Kernel Address Sanitizer (debug builds)
CONFIG_ARM64_MTE=y               # Memory Tagging Extension (ARMv8.5+)
```

### 8.1.4 Memory Zones and NUMA

The Linux kernel organizes physical memory into zones:

```mermaid
graph LR
    subgraph "Physical Memory Zones"
        DMA["ZONE_DMA<br/>(0-16 MB)<br/>Legacy DMA"]
        DMA32["ZONE_DMA32<br/>(0-4 GB)<br/>32-bit DMA"]
        NORMAL["ZONE_NORMAL<br/>(4+ GB)<br/>General purpose"]
        MOVABLE["ZONE_MOVABLE<br/>(configurable)<br/>Migration/hotplug"]
    end

    DMA --> DMA32 --> NORMAL --> MOVABLE
```

The lmkd daemon parses `/proc/zoneinfo` to understand memory pressure at the zone level. The
parsing code in `system/memory/lmkd/lmkd.cpp` defines these structures:

```c
// system/memory/lmkd/lmkd.cpp (from line 300)

/* Fields to parse in /proc/zoneinfo */
enum zoneinfo_zone_field {
    ZI_ZONE_NR_FREE_PAGES = 0,
    ZI_ZONE_MIN,
    ZI_ZONE_LOW,
    ZI_ZONE_HIGH,
    ZI_ZONE_PRESENT,
    ZI_ZONE_NR_FREE_CMA,
    ZI_ZONE_FIELD_COUNT
};

struct zoneinfo_zone {
    union zoneinfo_zone_fields fields;
    int64_t protection[MAX_NR_ZONES];
    int64_t max_protection;
};

struct zoneinfo {
    int node_count;
    struct zoneinfo_node nodes[MAX_NR_NODES];
    int64_t totalreserve_pages;
    int64_t total_inactive_file;
    int64_t total_active_file;
};
```

The `totalreserve_pages` field is the sum of each zone's `max_protection + high watermark`,
representing the minimum amount of memory the kernel reserves for its own operations. This is
critical for lmkd's calculation of available memory.

### 8.1.5 Zygote and Copy-on-Write

The Zygote process is central to Android's memory efficiency. Every app process is forked from
Zygote, which pre-loads the entire Android framework (approximately 100+ MB of class libraries,
resources, and native code). Thanks to copy-on-write (CoW), all these pages are physically shared
between Zygote and every forked app process until they are modified.

```mermaid
graph TD
    subgraph "Zygote Fork and CoW"
        Zygote["Zygote Process<br/>~150 MB loaded<br/>Framework classes<br/>Boot image<br/>Shared libraries"]

        App1["App Process 1<br/>Shares Zygote pages<br/>+ 30 MB private"]
        App2["App Process 2<br/>Shares Zygote pages<br/>+ 45 MB private"]
        App3["App Process 3<br/>Shares Zygote pages<br/>+ 20 MB private"]
    end

    subgraph "Physical Memory"
        Shared["Shared Pages (~100 MB)<br/>Framework classes<br/>Boot image<br/>(read-only, shared by all)"]
        CoW1["CoW Pages (App 1)<br/>Modified framework data<br/>~10 MB"]
        CoW2["CoW Pages (App 2)<br/>Modified framework data<br/>~15 MB"]
        CoW3["CoW Pages (App 3)<br/>Modified framework data<br/>~5 MB"]
        Private1["Private Pages (App 1)<br/>App-specific heap<br/>~20 MB"]
        Private2["Private Pages (App 2)<br/>App-specific heap<br/>~30 MB"]
        Private3["Private Pages (App 3)<br/>App-specific heap<br/>~15 MB"]
    end

    Zygote -->|"fork()"| App1
    Zygote -->|"fork()"| App2
    Zygote -->|"fork()"| App3

    App1 --> Shared
    App2 --> Shared
    App3 --> Shared

    App1 --> CoW1
    App1 --> Private1
    App2 --> CoW2
    App2 --> Private2
    App3 --> CoW3
    App3 --> Private3

    style Shared fill:#44cc44,color:#000
```

Without Zygote and CoW, each of those three apps would need its own copy of the framework,
tripling the memory consumption for shared code. With CoW, the physical cost is:

- **Without CoW**: 3 x 150 MB = 450 MB for framework + 95 MB private = 545 MB total
- **With CoW**: 100 MB shared + 30 MB CoW pages + 65 MB private = 195 MB total

This difference is multiplied across the 20-40 processes typically running on an Android device.

### 8.1.6 Memory Reclaim Mechanisms

The kernel employs several mechanisms to reclaim memory when pressure increases:

#### Kernel memory reclaim flow

```mermaid
flowchart TD
    Pressure["Memory Pressure<br/>Detected"] --> Watermark{"Below which<br/>watermark?"}

    Watermark -->|"HIGH"| Watch["kswapd may<br/>start soon"]

    Watermark -->|"LOW"| kswapd["kswapd (background)<br/>Scans inactive lists<br/>Evicts file pages<br/>Swaps anon pages"]

    Watermark -->|"MIN"| DirectRecl["Direct Reclaim<br/>(synchronous, blocking)<br/>Allocating process waits<br/>Scans all LRU lists"]

    DirectRecl -->|"No progress"| OOM["OOM Killer<br/>(last resort)<br/>Kernel selects victim<br/>Based on oom_score"]

    kswapd --> FileEvict["File page eviction<br/>(clean: discard<br/>dirty: writeback first)"]
    kswapd --> AnonSwap["Anonymous swap<br/>(compress to zRAM)"]
    kswapd --> SlabShrink["Slab shrinking<br/>(dentry/inode caches)"]

    DirectRecl --> FileEvict
    DirectRecl --> AnonSwap
    DirectRecl --> SlabShrink

    Note1["Android adds: lmkd kills<br/>processes before OOM killer<br/>is needed"]

    style OOM fill:#cc2222,color:#fff
    style Note1 fill:#ffcc00,color:#000
```

The page reclaim algorithm uses two key metrics:

- **Inactive ratio**: Pages are demoted from active to inactive lists based on access patterns.
  Pages that have not been accessed recently are more likely to be evicted.
- **Scan priority**: Higher priority means more pages are scanned per reclaim cycle. Direct
  reclaim uses higher priority than kswapd.

### 8.1.7 The Page Cache

The Linux page cache keeps recently read file data in memory. On Android, this is especially
important because:

1. **App launch speed** depends on having APK contents (DEX, resources, native libraries) in the
   page cache.
2. **The page cache is evictable** -- the kernel reclaims these pages under memory pressure, which
   is why the file cache size factors into lmkd's killing decisions.
3. **Active vs. Inactive lists** -- the kernel maintains LRU lists to decide which pages to evict
   first. lmkd reads these via `/proc/meminfo`:

```c
// system/memory/lmkd/lmkd.cpp (enum meminfo_field, from line 391)
enum meminfo_field {
    MI_NR_FREE_PAGES = 0,
    MI_CACHED,
    MI_SWAP_CACHED,
    MI_BUFFERS,
    MI_SHMEM,
    MI_UNEVICTABLE,
    MI_TOTAL_SWAP,
    MI_FREE_SWAP,
    MI_ACTIVE_ANON,
    MI_INACTIVE_ANON,
    MI_ACTIVE_FILE,
    MI_INACTIVE_FILE,
    MI_SRECLAIMABLE,
    MI_SUNRECLAIM,
    MI_KERNEL_STACK,
    MI_PAGE_TABLES,
    // ...
    MI_FIELD_COUNT
};
```

---

## 8.2 Low Memory Killer Daemon (lmkd)

The Low Memory Killer Daemon is the central userspace component responsible for keeping the
Android system responsive under memory pressure. When physical memory runs low, lmkd selects and
kills processes to free memory before the system enters an unrecoverable out-of-memory (OOM)
state.

**Source directory**: `system/memory/lmkd/`

| File | Purpose |
|---|---|
| `lmkd.cpp` | Main daemon implementation |
| `lmkd.rc` | Init service definition |
| `lmkd.h` (in `include/`) | Command protocol definitions |
| `reaper.cpp` / `reaper.h` | Asynchronous process reaping with `process_mrelease()` |
| `watchdog.cpp` / `watchdog.h` | Watchdog timer to detect lmkd hangs |
| `statslog.cpp` / `statslog.h` | Statistics logging for kill events |
| `libpsi/psi.cpp` | PSI (Pressure Stall Information) monitor interface |

### 8.2.1 Historical Context: From Kernel Driver to Userspace Daemon

Android originally used an in-kernel Low Memory Killer (LMK) driver located at
`drivers/staging/android/lowmemorykiller.c`. This kernel driver operated by hooking into the
kernel's shrink callback mechanism. When memory fell below configured thresholds, the driver
would walk the process list and kill the process with the highest `oom_adj_score` exceeding the
threshold.

The migration to a userspace daemon (lmkd) happened for several reasons:

1. **Staging driver removal**: The kernel community rejected the LMK driver from the staging tree.
2. **Flexibility**: A userspace daemon can be updated independently of the kernel.
3. **PSI integration**: The Pressure Stall Information (PSI) framework in modern kernels provides a
   better signal for memory pressure than the old vmpressure events.
4. **Better kill strategies**: Userspace has access to more process metadata.

In Android 17 QPR2, lmkd removes all remaining support for the legacy in-kernel
`/sys/module/lowmemorykiller` driver. It drops the `INKERNEL_MINFREE_PATH` and
`INKERNEL_ADJ_PATH` sysfs paths and its epoll event slot. Every device now runs the userspace
daemon exclusively.

### 8.2.2 lmkd Service Configuration

The daemon is started by Android's init system via its `.rc` file:

```
# system/memory/lmkd/lmkd.rc (lines 1-8)
service lmkd /system/bin/lmkd
    class core
    user lmkd
    group lmkd system readproc
    capabilities DAC_OVERRIDE KILL IPC_LOCK SYS_NICE SYS_RESOURCE
    critical
    socket lmkd seqpacket+passcred 0660 system system
    task_profiles ServiceCapacityLow
```

Key aspects of this configuration:

- **`class core`**: lmkd starts in the core service class, meaning it launches early in boot.
- **`user lmkd`**: Runs as a dedicated user for security isolation.
- **`capabilities`**: Requires `CAP_KILL` to terminate processes, `CAP_DAC_OVERRIDE` to write to
  `/proc/[pid]/oom_score_adj`, and `CAP_SYS_RESOURCE` for resource adjustments.
- **`critical`**: If lmkd crashes, the system will reboot (it is that essential).
- **`socket lmkd`**: Creates a Unix domain socket for communication with ActivityManagerService.
- **Reinit triggers**: The `.rc` file includes property triggers (lines 10-72) that reinitialize
  lmkd when experiment flags change via `persist.device_config.lmkd_native.*` properties.

### 8.2.3 Communication Protocol

lmkd communicates with the framework (primarily `ProcessList.java` in ActivityManagerService) over
a Unix domain socket. The protocol is defined in `include/lmkd.h`:

```c
// system/memory/lmkd/include/lmkd.h (lines 29-42)
enum lmk_cmd {
    LMK_TARGET = 0,         /* Associate minfree with oom_adj_score */
    LMK_PROCPRIO,           /* Register a process and set its oom_adj_score */
    LMK_PROCREMOVE,         /* Unregister a process */
    LMK_PROCPURGE,          /* Purge all registered processes */
    LMK_GETKILLCNT,         /* Get number of kills */
    LMK_SUBSCRIBE,          /* Subscribe for asynchronous events */
    LMK_PROCKILL,           /* Unsolicited msg to subscribed clients on proc kills */
    LMK_UPDATE_PROPS,       /* Reinit properties */
    LMK_STAT_KILL_OCCURRED, /* Unsolicited msg for statsd logging */
    LMK_START_MONITORING,   /* Start psi monitoring if skipped earlier */
    LMK_BOOT_COMPLETED,     /* Notify LMKD boot is completed */
    LMK_PROCS_PRIO,         /* Register processes and set the same oom_adj_score */
};
```

The message flow during normal operation:

```mermaid
sequenceDiagram
    participant AMS as ActivityManagerService (ProcessList.java)
    participant LMKD as lmkd daemon
    participant Kernel as Linux Kernel

    AMS->>LMKD: LMK_TARGET (set minfree levels)
    AMS->>LMKD: LMK_PROCPRIO (register process, set oom_adj)
    AMS->>LMKD: LMK_SUBSCRIBE (subscribe to kill events)

    Note over Kernel: Memory pressure increases

    Kernel-->>LMKD: PSI event (epoll notification)
    LMKD->>LMKD: Parse /proc/meminfo, /proc/zoneinfo, /proc/vmstat
    LMKD->>LMKD: Calculate memory state, check thresholds
    LMKD->>Kernel: SIGKILL target process (via pidfd_send_signal)
    LMKD->>AMS: LMK_PROCKILL (notify of kill)
    LMKD->>AMS: LMK_STAT_KILL_OCCURRED (kill stats for statsd)

    AMS->>LMKD: LMK_PROCREMOVE (process died)
```

Each packet starts with an `int` command code in network byte order, followed by command-specific
fields. For example, the `LMK_PROCPRIO` packet carries:

```c
// system/memory/lmkd/include/lmkd.h (lines 116-124)
struct lmk_procprio {
    pid_t pid;
    uid_t uid;
    int oomadj;
    enum proc_type ptype;
    // Whether this procprio is for lmkd only. If set, the procprio update will
    // not be sent to kernel.
    bool for_lmkd_only;
};
```

The `LMK_PROCS_PRIO` command (line 41) is an optimization. It allows batching of multiple process
priority updates in a single packet. This reduces socket round-trips when many process priorities
change at the same time (e.g., during activity transitions).

### 8.2.4 OOM Adjustment Scores

Every process in Android has an OOM adjustment score (`oom_adj_score`) that indicates its
importance. Lower scores mean higher importance. lmkd writes this value to
`/proc/[pid]/oom_score_adj` and uses it to decide which processes to kill first.

The score ranges are defined in
`frameworks/base/services/core/java/com/android/server/am/psc/Constants.java`
(`ProcessList.java` static-imports them):

| Constant | Value | Process Type |
|---|---|---|
| `NATIVE_ADJ` | -1000 | Native system daemons |
| `SYSTEM_ADJ` | -900 | system_server |
| `PERSISTENT_PROC_ADJ` | -800 | Persistent system processes |
| `PERSISTENT_SERVICE_ADJ` | -700 | Persistent services |
| `FOREGROUND_APP_ADJ` | 0 | Currently visible foreground app |
| `VISIBLE_APP_ADJ` | 100 | Visible but not focused activity |
| `PERCEPTIBLE_APP_ADJ` | 200 | Perceptible to user (e.g., playing audio) |
| `PERCEPTIBLE_LOW_APP_ADJ` | 250 | Low-priority perceptible |
| `BACKUP_APP_ADJ` | 300 | Performing backup |
| `HEAVY_WEIGHT_APP_ADJ` | 400 | Heavy-weight background process |
| `SERVICE_ADJ` | 500 | Running a service |
| `HOME_APP_ADJ` | 600 | Launcher app |
| `PREVIOUS_APP_ADJ` | 700 | Previous foreground app |
| `SERVICE_B_ADJ` | 800 | B-list service |
| `CACHED_APP_MIN_ADJ` | 900 | Minimum cached (empty) process score |
| `CACHED_APP_LMK_FIRST_ADJ` | 950 | First cached process to kill |
| `CACHED_APP_MAX_ADJ` | 999 | Maximum cached process score |

```mermaid
graph LR
    subgraph "OOM Adjustment Score Spectrum"
        direction LR
        A["-1000<br/>NATIVE"] --> B["-900<br/>SYSTEM"] --> C["-800<br/>PERSISTENT"]
        C --> D["0<br/>FOREGROUND"] --> E["100<br/>VISIBLE"]
        E --> F["200<br/>PERCEPTIBLE"] --> G["500<br/>SERVICE"]
        G --> H["700<br/>PREVIOUS"] --> I["900-999<br/>CACHED"]
    end

    style A fill:#00aa00,color:#fff
    style D fill:#88cc00,color:#000
    style I fill:#ff4444,color:#fff
```

lmkd maintains a doubly-linked list sorted by OOM score to quickly find the highest-score
(least important) process:

```c
// system/memory/lmkd/lmkd.cpp (struct proc line 522; pidhash/procadjslot_list line 539+)
struct proc {
    struct adjslot_list asl;
    int pid;
    int pidfd;
    CgroupFD cgroupfd;
    uid_t uid;
    int oomadj;
    pid_t reg_pid;
    bool valid;
    struct proc *pidhash_next;
};

#define PIDHASH_SZ 1024
static struct proc *pidhash[PIDHASH_SZ];
#define pid_hashfn(x) ((((x) >> 8) ^ (x)) & (PIDHASH_SZ - 1))

#define ADJTOSLOT(adj) ((adj) + -OOM_SCORE_ADJ_MIN)
#define ADJTOSLOT_COUNT (ADJTOSLOT(OOM_SCORE_ADJ_MAX) + 1)
static struct adjslot_list procadjslot_list[ADJTOSLOT_COUNT];
```

The `procadjslot_list` is an array of 2001 slots (from -1000 to +1000), where each slot is a
linked list of processes with that OOM score. This allows O(1) lookup of the highest-score
process by scanning backwards from slot 2000.

### 8.2.5 PSI-Based Kill Triggers

Modern lmkd uses the kernel's Pressure Stall Information (PSI) framework as its primary trigger
for kill decisions. PSI measures the percentage of time that tasks are stalled waiting for memory
resources.

The PSI interface is accessed through `/proc/pressure/memory`, which reports:

```
some avg10=0.00 avg60=0.00 avg300=0.00 total=0
full avg10=0.00 avg60=0.00 avg300=0.00 total=0
```

- **`some`**: At least one task is stalled on memory.
- **`full`**: All non-idle tasks are stalled on memory simultaneously.

lmkd defines three pressure levels, with compile-time default thresholds:

```c
// system/memory/lmkd/lmkd.cpp (enum vmpressure_level line 158; psi_thresholds line 223)
enum vmpressure_level {
    VMPRESS_LEVEL_LOW = 0,
    VMPRESS_LEVEL_MEDIUM,
    VMPRESS_LEVEL_CRITICAL,
    VMPRESS_LEVEL_COUNT
};

static struct psi_threshold psi_thresholds[VMPRESS_LEVEL_COUNT] = {
    { PSI_SOME, 70 },    /* 70ms out of 1sec for partial stall */
    { PSI_SOME, 100 },   /* 100ms out of 1sec for partial stall */
    { PSI_FULL, 70 },    /* 70ms out of 1sec for complete stall */
};
```

These static values are only the fallback for the legacy minfree-based strategy.

In the default
new-strategy mode (`use_new_strategy` is true whenever `ro.lmk.use_minfree_levels` is false, its
default), `init_psi_monitors()` overwrites the table before registration. The LOW threshold is
set to 0. `init_mp_psi()` skips registration when the threshold is 0, so no LOW monitor
exists. MEDIUM becomes `psi_partial_stall_ms` (`some`, 70 ms/1 s by default, 200 ms on
low-RAM devices). CRITICAL becomes `psi_complete_stall_ms` (`full`, 700 ms/1 s). In practice
only two PSI monitors are registered.

The PSI monitor library (`system/memory/lmkd/libpsi/psi.cpp`) registers triggers with the kernel:

```c
// system/memory/lmkd/libpsi/psi.cpp (lines 36-83)
int init_psi_monitor(enum psi_stall_type stall_type, int threshold_us,
                     int window_us, enum psi_resource resource) {
    int fd;
    char buf[256];

    fd = TEMP_FAILURE_RETRY(open(psi_resource_file[resource],
                                 O_WRONLY | O_CLOEXEC));
    if (fd < 0) {
        ALOGE("No kernel psi monitor support (errno=%d)", errno);
        return -1;
    }

    // Write trigger: "some 70000 1000000" means
    // "notify when 'some' stall exceeds 70ms in a 1000ms window"
    snprintf(buf, sizeof(buf), "%s %d %d",
             stall_type_name[stall_type], threshold_us, window_us);

    write(fd, buf, strlen(buf) + 1);
    return fd;  // fd can be added to epoll
}
```

The returned file descriptor is added to lmkd's epoll set. When the kernel detects that memory
stall time exceeds the threshold within the window, it triggers an `EPOLLPRI` event on the fd.

### 8.2.6 Kill Decision Logic

When a PSI event fires, lmkd enters its kill decision loop. The logic considers multiple factors:

#### lmkd PSI kill decision loop

```mermaid
flowchart TD
    A[PSI Event Received] --> B["Parse /proc/meminfo<br/>/proc/zoneinfo<br/>/proc/vmstat"]
    B --> C{"Check kill<br/>timeout"}
    C -->|Still waiting| D["Skip - previous kill<br/>not yet effective"]
    C -->|Timeout expired| E{"Evaluate memory<br/>conditions"}

    E --> F{"Thrashing?<br/>workingset_refault<br/>change > threshold"}
    E --> G{"Low swap?<br/>free_swap < threshold"}
    E --> H{"Low memory?<br/>free < minfree level"}
    E --> I{"Direct reclaim<br/>stalled?"}

    F --> J["Determine min_score_adj<br/>based on pressure level"]
    G --> J
    H --> J
    I --> J

    J --> K[find_and_kill_process]
    K --> L{kill_heaviest_task?}
    L -->|Yes| M["Kill process with<br/>highest RSS at<br/>or above min_score_adj"]
    L -->|No| N["Kill process with<br/>highest oom_adj at<br/>or above min_score_adj"]

    M --> O["Send SIGKILL via<br/>pidfd_send_signal"]
    N --> O
    O --> P["Reaper thread calls<br/>process_mrelease"]
    P --> Q["Log kill stats,<br/>notify AMS"]
```

The kill reasons are enumerated in the code:

```c
// system/memory/lmkd/statslog.h (lines 71-87)
enum kill_reasons {
    NONE = -1,
    PRESSURE_AFTER_KILL = 0,
    NOT_RESPONDING,
    LOW_SWAP_AND_THRASHING,
    LOW_MEM_AND_SWAP,
    LOW_MEM_AND_THRASHING,
    DIRECT_RECL_AND_THRASHING,
    LOW_MEM_AND_SWAP_UTIL,
    LOW_FILECACHE_AFTER_THRASHING,
    LOW_MEM,
    DIRECT_RECL_STUCK,
    /* reserve aosp kill 0 ~ 999 */
    VENDOR_KILL_REASON_BASE = 1000,
    VENDOR_KILL_REASON_END = VENDOR_KILL_REASON_BASE + NUM_VENDOR_LMK_KILL_REASON - 1,
    KILL_REASON_COUNT
};
```

The memory available calculation is nuanced. lmkd computes "easy available" memory that accounts
for file cache evictability and swap compression:

```c
// system/memory/lmkd/lmkd.cpp (inside meminfo_parse, from line 1849; this block at line 1875)
mi->field.easy_available = mi->field.nr_free_pages;
if (relaxed_available_memory && swap_compression_ratio) {
    mi->field.easy_available += mi->field.active_file
                              + mi->field.inactive_file;
    mi->field.easy_available -= mi->field.dirty;

    int64_t anon_pages = mi->field.active_anon + mi->field.inactive_anon;
    mi->field.easy_available +=
        (swap_compression_ratio - swap_compression_ratio_div)
        * anon_pages / swap_compression_ratio;
} else {
    mi->field.easy_available += mi->field.inactive_file;
}
```

This calculation recognizes that:

- Free pages are immediately available.
- File-backed pages (active and inactive) can be evicted to reclaim memory.
- Dirty pages need to be written back first, so they are subtracted.
- Anonymous pages can be swapped, but zRAM compression means they only free
  `(1 - 1/compression_ratio)` of their original size.

### 8.2.7 The Full Kill Decision State Machine

The complete PSI event handler (`__mp_event_psi`) in `lmkd.cpp` implements a sophisticated
state machine that evaluates multiple memory conditions before deciding whether to kill:

```c
// system/memory/lmkd/lmkd.cpp (__mp_event_psi, from line 2683, abbreviated)
static void __mp_event_psi(enum event_source source,
                           union psi_event_data data,
                           uint32_t events,
                           struct polling_params *poll_params) {
    static int64_t init_ws_refault;
    static int64_t prev_workingset_refault;
    static int64_t base_file_lru;
    static bool killing;
    static int thrashing_limit = thrashing_limit_pct;
    static struct wakeup_info wi;
    static int max_thrashing = 0;

    union meminfo mi;
    union vmstat vs;
    struct psi_data psi_data;
    int64_t thrashing = 0;
    bool swap_is_low = false;
    enum kill_reasons kill_reason = NONE;
    // ...

    // Step 1: Rate-limit based on pending kills
    bool kill_pending = is_kill_pending();
    if (kill_pending && (kill_timeout_ms == 0 ||
        get_time_diff_ms(&last_kill_tm, &curr_tm)
            < static_cast<long>(kill_timeout_ms))) {
        wi.skipped_wakeups++;
        goto no_kill;
    }

    // Step 2: Parse all memory state
    vmstat_parse(&vs);
    meminfo_parse(&mi);

    // Step 3: Calculate thrashing percentage
    thrashing = (workingset_refault_file - init_ws_refault) * 100
                / (base_file_lru + 1);
    thrashing += prev_thrash_growth;

    // Step 4: Check swap levels
    swap_is_low = get_free_swap(&mi) < swap_low_threshold;

    // Step 5: Identify reclaim state
    in_direct_reclaim = vs.field.pgscan_direct != init_pgscan_direct;
    in_kswapd_reclaim = vs.field.pgscan_kswapd != init_pgscan_kswapd;

    // Step 6: Check watermarks
    wmark = get_lowest_watermark(&mi, &watermarks);

    // Step 7: Determine kill reason based on combined state
    if (cycle_after_kill && wmark < WMARK_LOW) {
        kill_reason = PRESSURE_AFTER_KILL;
    } else if (level == VMPRESS_LEVEL_CRITICAL && events != 0 &&
               wmark <= WMARK_HIGH) {
        kill_reason = NOT_RESPONDING;
    } else if (swap_is_low && thrashing > thrashing_limit_pct) {
        kill_reason = LOW_SWAP_AND_THRASHING;
    } else if (swap_is_low && wmark < WMARK_HIGH) {
        kill_reason = LOW_MEM_AND_SWAP;
    } else if (reclaim == DIRECT_RECLAIM && thrashing > thrashing_limit) {
        kill_reason = DIRECT_RECL_AND_THRASHING;
    } // ... more conditions
}
```

In Android 17 QPR2, lmkd guards the `VMPRESS_LEVEL_CRITICAL` branch on `wmark <= WMARK_HIGH`
(`system/memory/lmkd/lmkd.cpp:2945`). This guard stops a full PSI stall from triggering a
`NOT_RESPONDING` kill when the device is not actually low on memory.

#### lmkd full kill decision tree

```mermaid
flowchart TB
    subgraph Prep["1. Event & State"]
        direction LR
        Start["PSI Event"] --> ParseState["Parse meminfo,<br/>vmstat, zoneinfo"]
        ParseState --> KillPending{"Previous kill<br/>still pending?"}
        KillPending -->|"Yes, within timeout"| Skip["Skip this event"]
        KillPending -->|"No / timeout expired"| CalcState["Calculate:<br/>thrashing %, swap util,<br/>watermark, reclaim state"]
    end

    subgraph P1["2. Critical & Swap Checks (1-5)"]
        direction LR
        Cond1{"Previous kill AND<br/>wmark below LOW?"} -->|"No"| Cond2{"Critical PSI AND<br/>wmark <= HIGH?"}
        Cond2 -->|"No"| Cond3{"Low swap AND<br/>thrashing > limit?"}
        Cond3 -->|"No"| Cond4{"Low swap AND<br/>low watermark?"}
        Cond4 -->|"No"| Cond5{"High swap<br/>utilization?"}

        Cond1 -->|"Yes"| R1["PRESSURE_AFTER_KILL<br/>min_adj from config"]
        Cond2 -->|"Yes"| R2["NOT_RESPONDING<br/>min_adj = 0"]
        Cond3 -->|"Yes"| R3["LOW_SWAP_AND_<br/>THRASHING<br/>min_adj = PERCEPTIBLE_<br/>APP_ADJ+1 (or 0)"]
        Cond4 -->|"Yes"| R4["LOW_MEM_AND_SWAP<br/>min_adj = PERCEPTIBLE_<br/>APP_ADJ+1 (or 0)"]
        Cond5 -->|"Yes"| R5["LOW_MEM_AND_<br/>SWAP_UTIL<br/>min_adj = 0"]

        R1 --> Kill1["find_and_kill_process"]
        R2 --> Kill1
        R3 --> Kill1
        R4 --> Kill1
        R5 --> Kill1
    end

    subgraph P2["3. Thrashing, Reclaim & Fallback Checks (6-10)"]
        direction LR
        Cond6{"Thrashing AND<br/>low watermark?"} -->|"No"| Cond7{"Direct reclaim<br/>AND thrashing?"}
        Cond7 -->|"No"| Cond8{"Direct reclaim<br/>stuck?"}
        Cond8 -->|"No"| Cond9{"File cache low<br/>after thrashing?"}
        Cond9 -->|"No"| Cond10{"No reason yet AND<br/>wmark below HIGH?"}
        Cond10 -->|"No"| NoKill["No kill needed"]

        Cond6 -->|"Yes"| R6["LOW_MEM_AND_<br/>THRASHING<br/>min_adj = PERCEPTIBLE_<br/>APP_ADJ+1 (unless crit)"]
        Cond7 -->|"Yes"| R7["DIRECT_RECL_AND_<br/>THRASHING<br/>min_adj = PERCEPTIBLE_<br/>APP_ADJ+1 (unless crit)"]
        Cond8 -->|"Yes"| R8["DIRECT_RECL_STUCK<br/>min_adj = 0"]
        Cond9 -->|"Yes"| R9["LOW_FILECACHE_<br/>AFTER_THRASHING<br/>min_adj = PERCEPTIBLE_<br/>APP_ADJ+1"]
        Cond10 -->|"Yes"| R10["LOW_MEM<br/>min_adj =<br/>lowmem_min_oom_score"]

        R6 --> Kill2["find_and_kill_process"]
        R7 --> Kill2
        R8 --> Kill2
        R9 --> Kill2
        R10 --> Kill2
    end

    Prep --> P1
    P1 -->|"No match in checks 1-5"| P2

    style R1 fill:#cc4444,color:#fff
    style R2 fill:#cc4444,color:#fff
    style R3 fill:#cc4444,color:#fff
    style R4 fill:#cc4444,color:#fff
    style R5 fill:#cc4444,color:#fff
    style R6 fill:#cc4444,color:#fff
    style R7 fill:#cc4444,color:#fff
    style R8 fill:#cc4444,color:#fff
    style R9 fill:#cc4444,color:#fff
    style R10 fill:#cc4444,color:#fff
    style NoKill fill:#44cc44,color:#000
    style Skip fill:#cccc44,color:#000
```

### 8.2.8 Watermark Calculation

lmkd calculates zone watermarks to understand how close the system is to OOM:

```c
// system/memory/lmkd/lmkd.cpp (get_lowest_watermark / calc_zone_watermarks, from line 2623)
enum zone_watermark {
    WMARK_MIN = 0,   // Below min: direct reclaim, risk of OOM
    WMARK_LOW,       // Below low: kswapd is active
    WMARK_HIGH,      // Below high: kswapd may start soon
    WMARK_NONE       // Above all watermarks: healthy
};

struct zone_watermarks {
    long high_wmark;
    long low_wmark;
    long min_wmark;
};

void calc_zone_watermarks(struct zoneinfo *zi,
                          struct zone_watermarks *watermarks) {
    memset(watermarks, 0, sizeof(struct zone_watermarks));

    for (int node_idx = 0; node_idx < zi->node_count; node_idx++) {
        struct zoneinfo_node *node = &zi->nodes[node_idx];
        for (int zone_idx = 0; zone_idx < node->zone_count; zone_idx++) {
            struct zoneinfo_zone *zone = &node->zones[zone_idx];
            if (!zone->fields.field.present) continue;

            watermarks->high_wmark += zone->max_protection
                                    + zone->fields.field.high;
            watermarks->low_wmark  += zone->max_protection
                                    + zone->fields.field.low;
            watermarks->min_wmark  += zone->max_protection
                                    + zone->fields.field.min;
        }
    }
}

static enum zone_watermark get_lowest_watermark(
        union meminfo *mi, struct zone_watermarks *watermarks) {
    int64_t nr_free_pages = mi->field.nr_free_pages
                          - mi->field.cma_free;

    if (nr_free_pages < watermarks->min_wmark) return WMARK_MIN;
    if (nr_free_pages < watermarks->low_wmark) return WMARK_LOW;
    if (nr_free_pages < watermarks->high_wmark) return WMARK_HIGH;
    return WMARK_NONE;
}
```

The watermark hierarchy visualized:

```mermaid
graph TD
    subgraph "Memory Watermark Levels"
        direction TB
        Full["Total Physical RAM"]
        HighW["HIGH Watermark<br/>kswapd might start"]
        LowW["LOW Watermark<br/>kswapd is active"]
        MinW["MIN Watermark<br/>Direct reclaim begins<br/>OOM risk HIGH"]
        Zero["0 free pages<br/>OOM Kill"]
    end

    Full -->|"Free memory decreasing"| HighW
    HighW -->|"Pressure increasing"| LowW
    LowW -->|"Severe pressure"| MinW
    MinW -->|"Critical"| Zero

    style Full fill:#44cc44,color:#000
    style HighW fill:#88cc44,color:#000
    style LowW fill:#cccc44,color:#000
    style MinW fill:#cc8844,color:#000
    style Zero fill:#cc2222,color:#fff
```

### 8.2.9 Victim Selection: find_and_kill_process

The victim selection algorithm iterates from the highest OOM score downward:

```c
// system/memory/lmkd/lmkd.cpp (find_and_kill_process, from line 2492)
static int find_and_kill_process(int min_score_adj,
                                 struct kill_info *ki,
                                 union meminfo *mi,
                                 struct wakeup_info *wi,
                                 struct timespec *tm,
                                 struct psi_data *pd) {
    int killed_size = 0;
    bool choose_heaviest_task = kill_heaviest_task;

    for (int i = OOM_SCORE_ADJ_MAX; i >= min_score_adj; i--) {
        struct proc *procp;

        if (!choose_heaviest_task && i <= PERCEPTIBLE_APP_ADJ) {
            // For perceptible processes, always kill heaviest
            // to minimize the number of victims
            choose_heaviest_task = true;
        }

        while (true) {
            procp = choose_heaviest_task ?
                proc_get_heaviest(i) : proc_adj_tail(i);

            if (!procp) break;

            killed_size = kill_one_process(procp, min_score_adj,
                                           ki, mi, wi, tm, pd);
            if (killed_size >= 0) {
                return killed_size;
            }
        }
    }
    return killed_size;
}
```

The function returns as soon as `kill_one_process()` succeeds (a non-negative result). Only if
every candidate fails does the outer loop fall through and return the last failure.

The dual selection strategy is important:

1. **For cached/background processes** (`oom_adj > PERCEPTIBLE_APP_ADJ`): Kill the
   least-recently-added (oldest) process at each score level. New registrations are inserted at
   the head of each adj slot. `proc_adj_tail` walks from the back. So the process that has been
   registered at that score the longest dies first.
2. **For perceptible processes** (`oom_adj <= 200`): Always kill the heaviest process
   (`proc_get_heaviest`), which reads `/proc/[pid]/statm` for each candidate. This minimizes the
   number of visible-to-user processes that must die.

The `proc_get_heaviest` function:

```c
// system/memory/lmkd/lmkd.cpp (proc_get_heaviest, from line 2167)
static struct proc *proc_get_heaviest(int oomadj) {
    struct adjslot_list *head = &procadjslot_list[ADJTOSLOT(oomadj)];
    struct adjslot_list *curr = head->next;
    struct proc *maxprocp = NULL;
    int maxsize = 0;

    // Optimization: if only one process, skip size lookup
    if ((curr != head) && (curr->next == head)) {
        return (struct proc *)curr;
    }

    while (curr != head) {
        int pid = ((struct proc *)curr)->pid;
        int tasksize = proc_get_size(pid);
        if (tasksize < 0) {
            // Process died, clean up
            struct adjslot_list *next = curr->next;
            pid_remove(pid);
            curr = next;
        } else {
            if (tasksize > maxsize) {
                maxsize = tasksize;
                maxprocp = (struct proc *)curr;
            }
            curr = curr->next;
        }
    }
    return maxprocp;
}
```

### 8.2.10 The Kill Execution: kill_one_process

Once a victim is selected, the kill is performed with extensive safety checks:

```c
// system/memory/lmkd/lmkd.cpp (kill_one_process, from line 2355, abbreviated)
static int kill_one_process(struct proc* procp, int min_oom_score,
                            struct kill_info *ki, union meminfo *mi,
                            struct wakeup_info *wi, struct timespec *tm,
                            struct psi_data *pd) {
    int pid = procp->pid;
    int pidfd = procp->pidfd;
    uid_t uid = procp->uid;
    char buf[pagesize];

    // Safety check 1: verify process is still valid
    if (!procp->valid || !read_proc_status(pid, buf, sizeof(buf))) {
        goto out;
    }

    // Safety check 2: detect PID reuse
    int64_t tgid;
    if (!parse_status_tag(buf, PROC_STATUS_TGID_FIELD, &tgid)) {
        goto out;
    }
    if (tgid != pid) {
        ALOGE("Possible pid reuse detected (pid %d, tgid %" PRId64 ")!",
              pid, tgid);
        goto out;
    }

    // Read RSS and swap for logging
    parse_status_tag(buf, PROC_STATUS_RSS_FIELD, &rss_kb);
    parse_status_tag(buf, PROC_STATUS_SWAP_FIELD, &swap_kb);

    // Hook: allow vendor code to free memory without killing
    result = lmkd_free_memory_before_kill_hook(procp, rss_kb / page_k,
                                                procp->oomadj, /*...*/);
    if (result > 0) {
        ALOGI("Skipping kill; %ld kB freed elsewhere.", result * page_k);
        return result;
    }

    // Execute the kill via the reaper (Reaper::kill returns true on success)
    start_wait_for_proc_kill(pidfd < 0 ? pid : pidfd);
    if (!reaper.kill({ pidfd, procp->cgroupfd, pid, uid }, false)) {
        stop_wait_for_proc_kill(false);
        ALOGE("kill(%d): errno=%d", pid, errno);
        // Delete the process record even on failure so we don't get stuck on it
        goto out;
    }

    // Log the kill
    ALOGI("Kill '%s' (%d), uid %d, oom_score_adj %d "
          "to free %" PRId64 "kB rss, %" PRId64 "kB swap; "
          "reason: %s",
          taskname, pid, uid, procp->oomadj, rss_kb, swap_kb,
          ki->kill_desc);
    killinfo_log(procp, min_oom_score, rss_kb, swap_kb,
                 ki, mi, wi, tm, pd);

    // Notify statsd and AMS (kill_st carries pid since Android 17 QPR2)
    kill_st.pid = static_cast<int32_t>(pid);
    stats_write_lmk_kill_occurred(&kill_st, mem_st);
    ctrl_data_write_lmk_kill_occurred((pid_t)pid, uid, rss_kb);

out:
    pid_remove(pid);
    return result;
}
```

In Android 17 QPR2, `LMK_KILL_OCCURRED_PACKET` (`system/memory/lmkd/statslog.h:100`,
`statslog.cpp:209`) carries the killed process's `pid` alongside its UID and memory counters.
`LmkdStatsReporter.logKillOccurred()`
(`frameworks/base/services/core/java/com/android/server/am/LmkdStatsReporter.java:68-100`) reads
that PID and looks up the victim's `procState` from `ActivityManagerService.mProcessStateInfoMap`
before writing the `LMK_KILL_OCCURRED` statsd atom.

The `lmkd_free_memory_before_kill_hook` is a vendor hook. It lets OEM-specific code free
memory (e.g., by compacting specific caches or dropping GPU resources) without actually killing
a process. If the hook frees enough memory, the kill is skipped entirely.

### 8.2.11 The Watchdog Kill Path

When lmkd's main event loop hangs (detected by the watchdog timer), the watchdog thread
performs its own emergency kill:

```c
// system/memory/lmkd/lmkd.cpp (watchdog_callback, from line 2243)
static void watchdog_callback() {
    int prev_pid = 0;

    ALOGW("lmkd watchdog timed out!");
    for (int oom_score = OOM_SCORE_ADJ_MAX; oom_score >= 0;) {
        struct proc target;

        if (!find_victim(oom_score, prev_pid, target)) {
            oom_score--;
            prev_pid = 0;
            continue;
        }

        if (target.valid &&
            reaper.kill({ target.pidfd, target.cgroupfd, target.pid, target.uid },
                        true /* synchronous */)) {
            ALOGW("lmkd watchdog killed process %d, oom_score_adj %d",
                  target.pid, oom_score);
            pid_invalidate(target.pid);
            break;
        }
        prev_pid = target.pid;
    }
}
```

The watchdog kill is **synchronous** (note the `true` parameter to `reaper.kill()`), meaning it
blocks until the kill completes. This is because the watchdog thread cannot
use the asynchronous reaper queue (the main thread that processes queue completions is hung).
The watchdog also uses `pid_invalidate()` instead of `pid_remove()` because the latter can only
be called from the main thread safely.

### 8.2.12 Thrashing Detection

lmkd detects memory thrashing by monitoring `workingset_refault` counters from `/proc/vmstat`:

```c
// system/memory/lmkd/lmkd.cpp (enum vmstat_field, from line 471)
enum vmstat_field {
    VS_FREE_PAGES,
    VS_INACTIVE_FILE,
    VS_ACTIVE_FILE,
    VS_WORKINGSET_REFAULT,
    VS_WORKINGSET_REFAULT_FILE,
    VS_PGSCAN_KSWAPD,
    VS_PGSCAN_DIRECT,
    VS_PGSCAN_DIRECT_THROTTLE,
    VS_PGREFILL,
    VS_FIELD_COUNT
};
```

A `workingset_refault` is a page that was recently evicted from the page cache and is now
being faulted back in. It is a strong signal that the system is thrashing. The thrashing percentage is
the growth in `workingset_refault_file`, as a percentage of the file-backed page cache size
(`nr_inactive_file + nr_active_file`) sampled at the start of the window. This
percentage is compared against configurable thresholds:

| Property | Default | Low RAM Default |
|---|---|---|
| `ro.lmk.thrashing_limit` | 100 | 30 |
| `ro.lmk.thrashing_limit_decay` | 10 | 50 |
| `ro.lmk.thrashing_limit_critical` | 300 | 300 |

### 8.2.13 The Reaper: Asynchronous Process Killing

When lmkd decides to kill a process, the actual killing is performed by a pool of reaper threads.
This design decouples the kill decision from the potentially slow process of reclaiming memory
from the killed process.

The `Reaper` class (`system/memory/lmkd/reaper.h` and `reaper.cpp`) manages a thread pool:

```c
// system/memory/lmkd/reaper.h (lines 37-71)
class Reaper {
public:
    struct target_proc {
        int pidfd;
        CgroupFD cgroupfd;
        pid_t pid;
        uid_t uid;
    };
private:
    static constexpr size_t THREAD_POOL_SIZE = 2;
    ThreadsafeQueue<target_proc> reap_queue_;
    // write side of the pipe to communicate kill failures with the main thread
    int comm_fd_;
    std::vector<std::thread> thread_pool_;
    bool debug_enabled_ = false;

    ThreadsafeQueue<std::pair<uid_t, pid_t>> setprio_queue_;
    std::thread setprio_thread_;
    // ...
};
```

The reaper thread's main loop:

1. **Pop** a kill target from the thread-safe reap queue.
2. **Kill the target's cgroup** -- `kill_cgroup_or_process()` writes to the cgroup's `cgroup.kill`
   (or walks `cgroup.procs`). It falls back to `pidfd_send_signal(SIGKILL)` for processes that
   are not in their own Android-managed cgroup (e.g., children of adbd). The pidfd avoids PID
   recycling races.
3. **Hand off priority adjustment** -- the victim's uid/pid goes to a dedicated
   `lmkd_setprio` thread. This thread moves the dying process into the LMKD reap-target cgroups,
   so its teardown can use the big cores.
4. **Call `process_mrelease()`** -- a Linux syscall (number 448) that triggers synchronous memory
   reclamation from the dying process.

```c
// system/memory/lmkd/reaper.cpp (lines 55-57, 166-209, abbreviated)
static int process_mrelease(int pidfd, unsigned int flags) {
    return syscall(__NR_process_mrelease, pidfd, flags);
}

void Reaper::reaper_main() {
    // ... pin the thread to big cores, raise its priority ...
    for (;;) {
        Reaper::target_proc target = reap_queue_.pop();

        if (!kill_cgroup_or_process(target)) {
            // Inform the main thread about failure to kill
            notify_kill_failure(target.pid);
            goto done;
        }

        setprio_queue_.push({target.uid, target.pid});

        if (process_mrelease(target.pidfd, 0)) {
            ALOGE("process_mrelease %d failed: %s",
                  target.pid, strerror(errno));
            goto done;
        }
done:
        close(target.pidfd);
        close(target.cgroupfd);
        reap_queue_.request_complete();
    }
}
```

The `process_mrelease()` syscall is significant because without it, memory from a killed process
is freed lazily by the kernel as part of `exit_mmap()`. With `process_mrelease()`, the calling
thread actively reclaims the dying process's memory, reducing the time between the kill decision
and actual memory availability.

### 8.2.14 The Watchdog

lmkd includes a watchdog timer (`system/memory/lmkd/watchdog.cpp`) to detect when the daemon
hangs -- which could be catastrophic since no processes would be killed during memory pressure:

```c
// system/memory/lmkd/watchdog.h (lines 23-39)
class Watchdog {
private:
    int timeout_;                  // 2 seconds (WATCHDOG_TIMEOUT_SEC)
    timer_t timer_;
    std::atomic<bool> timer_created_;
    void (*callback_)();
public:
    Watchdog(int timeout, void (*callback)())
        : timeout_(timeout), timer_created_(false), callback_(callback) {}
    bool init();
    bool start();
    bool stop();
    bool create_timer(sigset_t &sigset);
    void bite() const { if (callback_) callback_(); }
};
```

The watchdog uses a `CLOCK_MONOTONIC` timer with `SIGALRM` delivery. If lmkd's main event loop
does not disarm the watchdog within the 2-second timeout, the watchdog bites. Then `bite()` invokes
`watchdog_callback()`, which performs the emergency synchronous kill described in Section 8.2.11.
It does not abort the daemon.

### 8.2.15 Configurable Properties

lmkd reads configuration from system properties, with experiment overrides available:

```c
// system/memory/lmkd/lmkd.cpp (lines 108-110)
#define GET_LMK_PROPERTY(type, name, def) \
    property_get_##type("persist.device_config.lmkd_native." name, \
        property_get_##type("ro.lmk." name, def))
```

Key properties:

| Property | Default | Description |
|---|---|---|
| `ro.lmk.debug` | false | Enable verbose kill logging |
| `ro.lmk.kill_heaviest_task` | false | Kill by RSS rather than oom_adj |
| `ro.lmk.kill_timeout_ms` | 100 | Minimum time between kills |
| `ro.lmk.use_minfree_levels` | false | Use traditional minfree thresholds |
| `ro.lmk.psi_partial_stall_ms` | 70 (200 on low-RAM) | PSI some-stall threshold |
| `ro.lmk.psi_complete_stall_ms` | 700 | PSI full-stall threshold |
| `ro.lmk.psi_window_size_ms` | 1000 | PSI monitoring window |
| `ro.lmk.swap_free_low_percentage` | 10 | Low swap threshold |
| `ro.lmk.thrashing_limit` | 100 (30 on low-RAM) | Thrashing percentage threshold |
| `ro.lmk.swap_compression_ratio` | 1 | Expected zRAM compression ratio |
| `ro.lmk.filecache_min_kb` | 0 | Minimum file cache to maintain |
| `ro.lmk.direct_reclaim_threshold_ms` | 0 | Direct reclaim stall threshold |

### 8.2.16 Event Loop Architecture

The lmkd main event loop uses `epoll` to multiplex between multiple event sources:

```c
// system/memory/lmkd/lmkd.cpp (MAX_EPOLL_EVENTS, from line 281)
/*
 * 1 ctrl listen socket, 3 ctrl data socket, 3 memory pressure levels,
 * 1 fd to wait for process death + 1 fd to receive kill failure notifications
 * + 1 fd to receive memevent_listener notifications
 */
#define MAX_EPOLL_EVENTS (1 + MAX_DATA_CONN + VMPRESS_LEVEL_COUNT \
                          + 1 + 1 + 1)
```

```mermaid
graph TD
    subgraph "lmkd Event Loop (epoll)"
        EPoll["epoll_wait()"]

        subgraph "Event Sources"
            CtrlSock["Control socket<br/>(AMS connection)"]
            DataSock1["Data socket 1<br/>(AMS commands)"]
            DataSock2["Data socket 2<br/>(init)"]
            DataSock3["Data socket 3<br/>(tests)"]
            PSI_Med["PSI Medium<br/>(some 70ms/1s,<br/>200ms low-RAM)"]
            PSI_Crit["PSI Critical<br/>(full 700ms/1s)"]
            KillDone["pidfd<br/>(kill complete)"]
            KillFail["Reaper pipe<br/>(kill failure)"]
            MemEvent["memevent_listener<br/>(BPF events)"]
        end
    end

    CtrlSock -->|EPOLLIN| EPoll
    DataSock1 -->|EPOLLIN| EPoll
    DataSock2 -->|EPOLLIN| EPoll
    DataSock3 -->|EPOLLIN| EPoll
    PSI_Med -->|EPOLLPRI| EPoll
    PSI_Crit -->|EPOLLPRI| EPoll
    KillDone -->|EPOLLIN| EPoll
    KillFail -->|EPOLLIN| EPoll
    MemEvent -->|EPOLLIN| EPoll

    EPoll --> Handler["Event handler<br/>dispatch"]
    Handler --> CmdH["ctrl_command_handler()"]
    Handler --> PsiH["__mp_event_psi()"]
    Handler --> KillH["kill_done_handler()"]
    Handler --> FailH["kill_fail_handler()"]
```

The epoll capacity is sized for all three pressure levels. But as Section 8.2.5 explains, the
LOW monitor is not registered in the default new-strategy mode. So only the MEDIUM and CRITICAL
file descriptors appear in the event loop.

After receiving a PSI event, lmkd enters a polling mode where it periodically re-checks memory
conditions at short intervals:

| Constant | Value | Purpose |
|---|---|---|
| `PSI_POLL_PERIOD_SHORT_MS` | 10 ms | Polling interval during high pressure |
| `PSI_POLL_PERIOD_LONG_MS` | 100 ms | Polling interval during moderate pressure |
| `DEFAULT_PSI_WINDOW_SIZE_MS` | 1000 ms | PSI monitor window size |

This polling is necessary because PSI events are rate-limited (at most one per window), but
memory conditions can change rapidly within a window.

### 8.2.17 BPF Memory Event Integration

Modern lmkd integrates with the kernel's BPF (Berkeley Packet Filter) subsystem to receive
more granular memory events. The `memevent_listener` tracks direct reclaim and kswapd activity:

```c
// system/memory/lmkd/lmkd.cpp (line 182)
static std::unique_ptr<android::bpf::memevents::MemEventListener>
    memevent_listener(nullptr);
static struct timespec direct_reclaim_start_tm;
static struct timespec kswapd_start_tm;
```

The BPF programs are loaded after boot completion:

```c
// system/memory/lmkd/lmkd.cpp (LMK_BOOT_COMPLETED handler)
case LMK_BOOT_COMPLETED:
    // Initialize the memevent listener after boot is completed
    // to prevent waiting for BPF programs to be loaded
    init_memevent();
    boot_completed_handled = true;
    break;
```

This BPF integration provides more accurate reclaim detection than parsing `/proc/vmstat`
counters, which can miss short bursts of reclaim activity between polling intervals.

### 8.2.18 Swap Utilization Calculation

lmkd calculates swap utilization to detect when the swap subsystem is becoming saturated:

```c
// system/memory/lmkd/lmkd.cpp (calc_swap_utilization, from line 2666)
static int calc_swap_utilization(union meminfo *mi) {
    int64_t swap_used = mi->field.total_swap - get_free_swap(mi);
    int64_t total_swappable = mi->field.active_anon
                            + mi->field.inactive_anon
                            + mi->field.shmem + swap_used;
    return total_swappable > 0 ? (swap_used * 100) / total_swappable : 0;
}
```

This calculation represents the percentage of swappable memory that has already been swapped.
A high utilization (configurable via `ro.lmk.swap_util_max`) indicates that the system has
limited remaining capacity to swap out pages, making kills more urgent.

---

## 8.3 Cgroups and Memory Accounting

Android uses Linux cgroups (control groups) to organize processes into hierarchical groups for
resource management and accounting. Memory cgroups (`memcg`) are particularly important for
tracking per-app memory usage and enforcing soft limits.

### 8.3.1 Cgroup Versions

Android supports both cgroup v1 and cgroup v2. The lmkd code detects which version is in use:

```c
// system/memory/lmkd/statslog.h (lines 33-37)
enum class MemcgVersion {
    kNotFound,
    kV1,
    kV2,
};

MemcgVersion memcg_version();
```

On modern Android (Android 12+), cgroup v2 is preferred. The cgroup hierarchy is configured
during boot by init:

```
/dev/memcg/                          # cgroup v1 memory controller mount
/dev/memcg/apps/                     # All app processes
/dev/memcg/apps/uid_<uid>/           # Per-UID groups
/dev/memcg/apps/uid_<uid>/pid_<pid>/ # Per-process groups
/dev/memcg/system/                   # System processes

# cgroup v2 (unified hierarchy)
/sys/fs/cgroup/                      # Unified cgroup v2 mount
```

### 8.3.2 Process Group Assignment

When ActivityManagerService registers a process with lmkd via `LMK_PROCPRIO`, lmkd writes the
process's `/proc/[pid]/oom_score_adj`. It also sets a memory soft limit on the cgroup that the
process already belongs to. lmkd never moves a process between cgroups: membership is assigned by
ActivityManagerService through libprocessgroup, and lmkd only looks up the resulting attribute
paths.

```c
// system/memory/lmkd/lmkd.cpp (register_oom_adj_proc, from line 1070)
static void register_oom_adj_proc(const struct lmk_procprio& proc,
                                   struct ucred* cred) {
    char val[20];
    int soft_limit_mult;
    int oom_adj_score = proc.oomadj;
    // ... other locals elided ...

    /* lmkd should not change soft limits for services */
    if (proc.ptype == PROC_TYPE_APP && per_app_memcg) {
        if (proc.oomadj >= 900) {
            soft_limit_mult = 0;
        } else if (proc.oomadj >= 800) {
            soft_limit_mult = 0;
        } else if (proc.oomadj >= 700) {
            soft_limit_mult = 0;
        } else if (proc.oomadj >= 600) {
            // Launcher should be perceptible, don't kill it.
            oom_adj_score = 200;
            soft_limit_mult = 1;
        } else if (proc.oomadj >= 500) {
            soft_limit_mult = 0;
        } else if (proc.oomadj >= 400) {
            soft_limit_mult = 0;
        } else if (proc.oomadj >= 300) {
            soft_limit_mult = 1;
        } else if (proc.oomadj >= 200) {
            soft_limit_mult = 8;      // 64 MB
        } else if (proc.oomadj >= 100) {
            soft_limit_mult = 10;     // 80 MB
        } else if (proc.oomadj >= 0) {
            soft_limit_mult = 20;     // 160 MB
        } else {
            // Persistent processes: 512 MB
            soft_limit_mult = 64;
        }

        snprintf(val, sizeof(val), "%d",
                 soft_limit_mult * EIGHT_MEGA);  // EIGHT_MEGA = 1 << 23
        // Write to cgroup memory.soft_limit_in_bytes
        std::string soft_limit_path;
        CgroupGetAttributePathForTask("MemSoftLimit",
                                       proc.pid, &soft_limit_path);
        writefilestring(soft_limit_path.c_str(), val, !is_system_server);
    }
}
```

The soft limit multiplier translates to actual memory limits:

| OOM Score Range | Soft Limit Multiplier | Effective Limit |
|---|---|---|
| >= 900 (cached) | 0 | No limit |
| >= 700 (previous) | 0 | No limit |
| >= 600 (home) | 1 | 8 MB |
| >= 500 (service) | 0 | No limit |
| >= 400 (heavy-weight) | 0 | No limit |
| >= 300 (backup) | 1 | 8 MB |
| >= 200 (perceptible) | 8 | 64 MB |
| >= 100 (visible) | 10 | 80 MB |
| >= 0 (foreground) | 20 | 160 MB |
| < 0 (persistent) | 64 | 512 MB |

These are **soft limits**. The kernel will attempt to reclaim memory from processes that exceed
their soft limit before it reclaims from processes within their limit. But a process can use more
memory if available. Note the special handling of the home/launcher range. The `>= 600` branch
also remaps the registered `oom_adj_score` down to 200, so lmkd treats the launcher as
perceptible rather than killing it. The service (`>= 500`) and heavy-weight app (`>= 400`)
ranges get no soft limit at all.

### 8.3.3 Task Profiles

Android extends cgroup management with the task profiles framework, which provides a higher-level
API for assigning processes to cgroups:

```c
// Used in reaper.cpp (lines 106-108, in the lmkd_setprio thread)
set_process_group_and_prio(uid, pid,
    {"CPUSET_LMKD_REAP_TARGET", "SCHED_LMKD_REAP_TARGET"},
    ANDROID_PRIORITY_NORMAL);

// In reaper thread initialization (reaper.cpp, line 171)
SetTaskProfiles(tid, {"CPUSET_SP_FOREGROUND"}, true);
```

Task profiles are defined in JSON configuration files:

```
/etc/task_profiles.json          # Profile definitions
/etc/cgroups.json                # Cgroup controller configuration
```

Common task profiles used by the memory subsystem:

| Profile | Purpose |
|---|---|
| `ServiceCapacityLow` | Low CPU capacity for background services |
| `CPUSET_SP_FOREGROUND` | Foreground CPU set (all cores) |
| `SCHED_SP_FOREGROUND` | Foreground scheduling group |
| `CPUSET_LMKD_REAP_TARGET` | lmkd-specific aggregate resolving to `CPUSET_SP_FOREGROUND` for reap victims |
| `SCHED_LMKD_REAP_TARGET` | lmkd-specific aggregate resolving to `SCHED_SP_FOREGROUND` for reap victims |
| `HighEnergySaving` | Power-efficient execution for background tasks |
| `MaxPerformance` | Full performance for foreground apps |

### 8.3.4 Memory Cgroup Accounting

Memory cgroups track several counters for each group:

```
# Per-cgroup memory accounting files (cgroup v1)
memory.usage_in_bytes         # Current memory usage
memory.max_usage_in_bytes     # Peak memory usage
memory.limit_in_bytes         # Hard limit (OOM kill trigger)
memory.soft_limit_in_bytes    # Soft limit (reclaim priority)
memory.stat                   # Detailed statistics
memory.oom_control            # OOM killer settings

# Per-cgroup memory accounting files (cgroup v2)
memory.current                # Current memory usage
memory.high                   # High pressure threshold
memory.max                    # Hard limit
memory.stat                   # Detailed statistics
memory.events                 # OOM and other events
```

The `memory.stat` file provides granular breakdowns:

```mermaid
graph TD
    subgraph "memory.stat Breakdown"
        Total["memory.current<br/>(total usage)"]
        Anon["anon<br/>Anonymous pages<br/>(heap, stack)"]
        File["file<br/>File-backed pages<br/>(page cache)"]
        Kernel["kernel<br/>Kernel memory<br/>(slabs, page tables)"]
        Shmem["shmem<br/>Shared memory<br/>(tmpfs, ashmem)"]
        Swap["swap<br/>Swapped out pages"]
    end

    Total --> Anon
    Total --> File
    Total --> Kernel
    Total --> Shmem
    Total --> Swap
```

### 8.3.5 App Categories and Freezer Cgroup

Android 11 introduced the app freezer, which uses the cgroup freezer controller to suspend
background apps instead of killing them. Frozen apps consume zero CPU but retain their memory:

Android mounts the freezer as a cgroup v2 controller (`system/core/libprocessgroup/profiles/cgroups.json`),
so freezing is controlled through each process's own cgroup directory. There is no separate v1 `freezer/`
hierarchy:

```
/sys/fs/cgroup/uid_<uid>/pid_<pid>/               # Per-process cgroup directory
/sys/fs/cgroup/uid_<uid>/pid_<pid>/cgroup.freeze  # Write 1 to freeze, 0 to thaw
```

The `Frozen`/`Unfrozen` task profiles (`system/core/libprocessgroup/profiles/task_profiles.json`)
write `1` or `0` to `cgroup.freeze` via the `FreezerState` attribute.

The interaction between the freezer and lmkd is simple:

1. When an app goes to the background, ActivityManagerService may freeze it.
2. Frozen apps still consume memory -- their oom_adj is high, making them candidates for lmkd
   killing.
3. lmkd itself has no freezer awareness. It selects victims purely by oom_score_adj (and RSS for
   perceptible processes), with no preference between frozen and unfrozen apps. It needs no
   thaw step. The reaper's `cgroup.kill` write and `pidfd_send_signal(SIGKILL)` both terminate
   a process that the cgroup v2 freezer froze.

---

## 8.4 zRAM (Compressed Swap)

Android uses zRAM (compressed RAM disk) as its swap device instead of traditional disk-based
swap. zRAM compresses pages in memory before it stores them. This effectively increases the usable
memory capacity of the system, at the cost of CPU cycles for compression and decompression.

This section describes the zRAM mechanism itself: the kernel device, its allocator (zsmalloc),
and how lmkd reasons about compressed swap. Starting in Android 17, the *configuration and
maintenance* of zRAM no longer live in init scripts and `system_server`; they move into the new
`mmd` daemon. Where the subsections below show legacy init-script setup, treat it as the
mechanism `mmd` now drives. Section 8.10 documents the `mmd` ownership model, its `mmd.zram.*`
properties, and per-process writeback.

### 8.4.1 zRAM Architecture

```mermaid
graph TD
    subgraph "Physical RAM"
        subgraph "Normal Memory"
            Active["Active pages<br/>(in use)"]
            Inactive["Inactive pages<br/>(candidates for swap)"]
            Free["Free pages"]
        end

        subgraph "zRAM Device"
            Compressed["Compressed pages<br/>(avg ~2:1 ratio)"]
            Metadata["zRAM metadata<br/>(page tables, etc.)"]
        end
    end

    Inactive -->|"kswapd<br/>compresses"| Compressed
    Compressed -->|"page fault<br/>decompresses"| Active

    subgraph "Kernel Swap Subsystem"
        kswapd["kswapd<br/>(background reclaim)"]
        DirectReclaim["Direct reclaim<br/>(synchronous)"]
    end

    kswapd --> Inactive
    DirectReclaim --> Inactive
```

Key characteristics of zRAM on Android:

- **Compression algorithm**: LZ4 (default for speed) or ZSTD (better ratio, more CPU).
- **Typical compression ratio**: 2:1 to 3:1 for app data.
- **zRAM size**: Usually configured to 50-75% of physical RAM.
- **No disk swap**: Android deliberately avoids using flash storage for swap to preserve
  flash lifespan and avoid slow I/O stalls.

### 8.4.2 zRAM Configuration

Historically, zRAM was configured during boot through init scripts and the `swapon_all` builtin:

```shell
# Legacy init.rc zram configuration (pre-mmd path)
write /sys/block/zram0/comp_algorithm lz4
write /sys/block/zram0/disksize 2147483648   # 2 GB
swapon_all /vendor/etc/fstab.${ro.hardware}

# fstab entry
/dev/block/zram0  none  swap  defaults  zramsize=2147483648,zram_backingdev_size=512M
```

On Android 17, when `mmd.zram.enabled` is set, this work moves into the `mmd_setup` service. The
service sizes the device from `mmd.zram.size` (a byte count or a percentage of RAM, default
`50%`). It selects the compression algorithm from `mmd.zram.comp_algorithm`. Then it calls
`swapon` with an optional swap priority.

In that mode the zRAM setup inside `swapon_all` becomes a no-op and the legacy overlay
`config_zramWriteback` / `ro.zram.*` properties are ignored. The kernel sysfs nodes below still
exist and report the same statistics; only the writer changed. Section 8.10.2 walks through the
`mmd_setup` flow.

The kernel exposes zRAM statistics through `/sys/block/zram0/`:

| File | Content |
|---|---|
| `disksize` | Maximum uncompressed data size |
| `mem_used_total` | Actual memory consumed by compressed data |
| `orig_data_size` | Original (uncompressed) data size |
| `compr_data_size` | Compressed data size |
| `mem_limit` | Memory limit for zRAM |
| `comp_algorithm` | Compression algorithm in use |
| `num_reads` / `num_writes` | I/O statistics |

### 8.4.3 zsmalloc: The zRAM Memory Allocator

zRAM uses a specialized memory allocator called zsmalloc (from `mm/zsmalloc.c` in the kernel).
Traditional allocators like slab allocate in page-sized or larger chunks, which would waste
memory for the many small compressed objects that zRAM handles.

zsmalloc features:

- **Size classes**: Objects are grouped by size class (32 bytes to 4 KB).
- **Compaction**: Can compact partially-filled pages to reduce fragmentation.
- **No per-object metadata**: The allocator stores metadata separately from the data pages.
- **Page spanning**: A single zsmalloc object can span multiple physical pages.

```mermaid
graph TD
    subgraph "zsmalloc Internals"
        subgraph "Size Class 256 bytes"
            Page1["Physical Page 0<br/>16 objects"]
            Page2["Physical Page 1<br/>12 objects + 1 free"]
        end

        subgraph "Size Class 512 bytes"
            Page3["Physical Page 2<br/>8 objects"]
            Page4["Physical Page 3<br/>6 objects + 2 free"]
        end

        subgraph "Size Class 1024 bytes"
            Page5["Physical Page 4-5<br/>Spanning allocation<br/>4 objects"]
        end
    end
```

### 8.4.4 zRAM Tuning for Android

lmkd is acutely aware of zRAM's behavior. Several lmkd properties directly affect how swap
is considered in kill decisions:

```c
// system/memory/lmkd/lmkd.cpp (get_free_swap, around line 1901)
// In the case of ZRAM, mi->field.free_swap can't be used directly
// because swap space is taken from free memory or reclaimed.
// Use the lowest of free_swap and easily available memory to
// measure free swap because they represent how much swap space
// the system will consider to use and how much it can actually use.
static inline int64_t get_free_swap(union meminfo *mi) {
    if (swap_compression_ratio)
        return std::min(mi->field.free_swap,
                        mi->field.easy_available * swap_compression_ratio /
                        swap_compression_ratio_div);
    return mi->field.free_swap;
}
```

This is a critical insight. The free swap that the kernel reports (`SwapFree` in `/proc/meminfo`)
can be misleading on zRAM, because the swap space itself consumes physical RAM. Suppose the
system has 100 MB of free swap but only 50 MB of free physical RAM. Then it can only actually
swap 50 MB (before compression). The `swap_compression_ratio` property (default: 1:1) adjusts this
calculation.

### 8.4.5 zRAM Writeback

Android 10+ supports zRAM writeback, where cold compressed pages are written to a backing
device (typically a loop device over a file on `/data`). The underlying kernel interface is the
zRAM sysfs node set:

```
# Kernel sysfs interface (driven by mmd on Android 17)
write /sys/block/zram0/backing_dev /dev/block/loopX

# Trigger writeback of idle pages
write /sys/block/zram0/idle all
write /sys/block/zram0/writeback idle
```

Writeback reduces zRAM's memory footprint by moving infrequently accessed pages to flash. It is
used cautiously due to flash wear concerns. On Android 17, this whole-device "idle writeback" is
no longer a fixed init script. `mmd` decides *when* and *how much* to write back from policy
properties (`mmd.zram.writeback.*`). It also adapts the idle-page age dynamically, based on
memory utilization.

The kernel exposes idle tracking through `CONFIG_ZRAM_TRACK_ENTRY_ACTIME` /
`CONFIG_ZRAM_MEMORY_TRACKING`; when neither is present, `mmd` falls back to marking all pages idle
on a timer (`system/memory/mmd/src/zram/writeback.rs`, `system/memory/mmd/src/zram/idle.rs`). A17
also adds *per-process* writeback and prefetch on top of this whole-device path, covered in
Section 8.10.3. Section 8.10 documents the full set of writeback and recompression policy knobs.

### 8.4.6 Monitoring zRAM Performance

```shell
# Check zRAM status
adb shell cat /sys/block/zram0/mm_stat
# Output: orig_data_size compr_data_size mem_used_total mem_limit
#         max_used_total same_pages pages_compacted huge_pages

# Check swap usage
adb shell cat /proc/meminfo | grep -i swap
# SwapTotal:       2097148 kB
# SwapFree:        1234567 kB
# SwapCached:       123456 kB

# Check zRAM compression stats
adb shell cat /sys/block/zram0/stat
```

### 8.4.7 zRAM and lmkd Interaction Summary

The relationship between zRAM and lmkd's kill decisions is summarized in this diagram:

#### zRAM and lmkd memory pressure response

```mermaid
flowchart TD
    subgraph "Memory Pressure Response"
        Pressure["Memory pressure<br/>detected via PSI"]

        subgraph "Kernel Response"
            kswapd["kswapd daemon<br/>background reclaim"]
            DirectRecl["Direct reclaim<br/>synchronous, blocking"]
            FileEvict["Evict file pages<br/>from page cache"]
            AnonSwap["Swap anonymous pages<br/>to zRAM"]
        end

        subgraph "zRAM Processing"
            Compress["LZ4 compress page<br/>(4KB -> ~1.5KB typical)"]
            Store["Store in zsmalloc<br/>allocated memory"]
            Decompress["Decompress on fault<br/>(page needed again)"]
        end

        subgraph "lmkd Response"
            CheckSwap{"Free swap<br/>sufficient?"}
            CheckThrash{"Thrashing<br/>detected?"}
            Kill["Kill least important<br/>process"]
        end
    end

    Pressure --> kswapd
    kswapd --> FileEvict
    kswapd --> AnonSwap
    Pressure --> DirectRecl
    DirectRecl --> FileEvict
    DirectRecl --> AnonSwap

    AnonSwap --> Compress --> Store
    Store -->|Page fault| Decompress

    Pressure --> CheckSwap
    CheckSwap -->|Low| CheckThrash
    CheckThrash -->|Yes| Kill
    CheckSwap -->|OK| Monitor[Continue monitoring]
    CheckThrash -->|No| Monitor

    style Kill fill:#cc2222,color:#fff
    style Monitor fill:#44cc44,color:#000
```

### 8.4.8 Tuning zRAM for Different Device Classes

Different device classes require different zRAM configurations:

| Device Class | RAM | Recommended zRAM Size | Compression Algo | Notes |
|---|---|---|---|---|
| Low-RAM (Go) | 1-2 GB | 50% of RAM | LZ4 | Maximum swap, minimal CPU overhead |
| Mid-range | 4-6 GB | 50-75% of RAM | LZ4 | Balance between swap capacity and performance |
| Flagship | 8-12 GB | 50% of RAM | LZ4 or ZSTD | Can afford higher compression CPU cost |
| High-end | 16+ GB | 25-50% of RAM | ZSTD | Less swap needed, optimize compression ratio |

The `ro.lmk.swap_compression_ratio` property should be set to match the observed compression
ratio on each device:

```shell
# Measure actual compression ratio
adb shell "mm_stat=$(cat /sys/block/zram0/mm_stat); \
  orig=$(echo $mm_stat | awk '{print $1}'); \
  compr=$(echo $mm_stat | awk '{print $2}'); \
  ratio=$(echo \"scale=1; $orig / $compr\" | bc); \
  echo \"Actual compression ratio: ${ratio}:1\""

# Set the property accordingly
adb shell setprop persist.device_config.lmkd_native.swap_compression_ratio 3
adb shell setprop persist.device_config.lmkd_native.swap_compression_ratio_div 1
```

---

## 8.5 ION / DMA-BUF (Graphics Buffer Allocation)

Graphics buffers are among the largest memory consumers on an Android device. A single 1080p
RGBA buffer occupies approximately 8 MB. The graphics pipeline requires specialized allocation
mechanisms. These mechanisms can provide memory that both the CPU and various hardware accelerators
(GPU, video encoder/decoder, display controller, camera ISP) can access.

### 8.5.1 Evolution: ION to DMA-BUF Heaps

Android's graphics buffer allocation has evolved through several generations:

```mermaid
timeline
    title Graphics Buffer Allocation Evolution
    section Android 4.0-10
        ION allocator : "/dev/ion" device node
                      : Heap-based allocation (system, CMA, carveout)
                      : Custom IOCTL interface
    section Android 11+
        DMA-BUF Heaps : "/dev/dma_heap/" device directory
                      : Upstream Linux kernel support
                      : Per-heap device nodes
    section Transition
        BufferAllocator : Unified C++ wrapper
                        : Transparent fallback to ION
                        : Defined in libdmabufheap
    section Android 17
        ION removed : libdmabufheap drops the ION path
                    : Allocation goes straight to /dev/dma_heap/
                    : ION methods kept only as no-op shims
```

**Source directories**:

- `system/memory/libion/` -- Legacy ION userspace library (still present, no longer used by `BufferAllocator`)
- `system/memory/libdmabufheap/` -- DMA-BUF heap allocator (the only path in Android 17)
- `frameworks/native/libs/ui/` -- GraphicBuffer, Gralloc interface

Section 8.5.2 describes ION as it worked before the transition; Section 8.5.9 covers its removal in
Android 17.

### 8.5.2 The ION Allocator (Legacy)

ION provided heap-based memory allocation through the `/dev/ion` device. As libion looked before
Android 17 (this implementation no longer exists in the tree):

```c
// Historical libion implementation (pre-Android-17); removed from
// the current system/memory/libion/ion.c
int ion_open() {
    int fd = open("/dev/ion", O_RDONLY | O_CLOEXEC);
    if (fd < 0) ALOGE("open /dev/ion failed: %s", strerror(errno));
    return fd;
}

int ion_alloc(int fd, size_t len, size_t align,
              unsigned int heap_mask, unsigned int flags,
              ion_user_handle_t* handle) {
    struct ion_allocation_data data = {
        .len = len,
        .align = align,
        .heap_id_mask = heap_mask,
        .flags = flags,
    };
    return ion_ioctl(fd, ION_IOC_ALLOC, &data);
}
```

ION historically supported two kernel ABI versions (a "legacy" pre-4.12 interface and a "modern"
one), and libion used to probe which was in use. That probing is gone. In the current tree
`system/memory/libion/ion.c` is a small file of stubs. Every entry point in it fails
unconditionally, and `ion_is_legacy()` is a hardcoded `return 0`:

```c
// system/memory/libion/ion.c (lines 22-30, 62-63) -- the current stubs
int ion_open()
{ return -1; }

int ion_alloc(int, size_t, size_t, unsigned int,
              unsigned int, ion_user_handle_t *)
{ return -1; }

// ...

int ion_is_legacy(int)
{ return 0; }
```

ION heap types:

| Heap Type | Description | Use Case |
|---|---|---|
| `ION_HEAP_SYSTEM` | Pages from the buddy allocator | General-purpose buffers |
| `ION_HEAP_SYSTEM_CONTIG` | Physically contiguous pages | Hardware requiring contiguous DMA |
| `ION_HEAP_CARVEOUT` | Reserved physical memory region | Secure video, trusted execution |
| `ION_HEAP_DMA` (CMA) | Contiguous Memory Allocator | Camera, display |

### 8.5.3 DMA-BUF Heaps (Modern)

DMA-BUF heaps are the upstream Linux replacement for ION. Each heap exposes its own device node
under `/dev/dma_heap/`. In Android 17 this root is the only allocation path that the library
knows (see Section 8.5.9):

```c
// system/memory/libdmabufheap/BufferAllocator.cpp (line 37)
static constexpr char kDmaHeapRoot[] = "/dev/dma_heap/";
```

`OpenDmabufHeap()` (`system/memory/libdmabufheap/BufferAllocator.cpp:63`) opens `/dev/dma_heap/<name>`
read-only (`O_RDONLY | O_CLOEXEC`). In Android 17 QPR2, `/dev/udmabuf` also drops write
permissions to `0444` (`system/core/rootdir/ueventd.rc:67`), matching `/dev/dma_heap/system*`
(`0444`, lines 59-61).

`BufferAllocator::Alloc` opens the named heap and allocates from it. Earlier releases tried a
DMA-BUF heap first and fell back to `/dev/ion`. The current code drops that fallback and simply
fails if the heap does not exist. Android 17 QPR2 adds `buf_name` overloads to `Alloc()`
(`system/memory/libdmabufheap/include/BufferAllocator/BufferAllocator.h:51-52`) and `AllocSystem()`
(`BufferAllocator.h:70-71`), so callers can name buffers inline without a separate
`DmabufSetName()` ioctl:

```c
// system/memory/libdmabufheap/BufferAllocator.cpp (lines 126-139)
int BufferAllocator::Alloc(const std::string& heap_name, size_t len,
                           const std::string& buf_name, unsigned int) {
    int dma_buf_heap_fd = OpenDmabufHeap(heap_name);
    if (dma_buf_heap_fd < 0) return -1;

    return DmabufAllocInternal(heap_name, len, dma_buf_heap_fd, buf_name);
}

int BufferAllocator::Alloc(const std::string& heap_name, size_t len, unsigned int) {
    int dma_buf_heap_fd = OpenDmabufHeap(heap_name);
    if (dma_buf_heap_fd < 0) return -1;

    return DmabufAlloc(heap_name, len, dma_buf_heap_fd);
}
```

The allocation through DMA-BUF heaps uses a simple ioctl, followed by `DMA_BUF_SET_NAME_B` when
naming the buffer (defaulting to `heap_name` if `buf_name` is empty):

```c
// system/memory/libdmabufheap/BufferAllocator.cpp (lines 87-109)
static int DmabufAllocInternal(const std::string& heap_name, size_t len,
                               int heap_fd, const std::string& buf_name) {
    if (heap_fd < 0) return heap_fd;

    struct dma_heap_allocation_data heap_data{
        .len = len,
        .fd_flags = O_RDWR | O_CLOEXEC,
    };

    auto ret = TEMP_FAILURE_RETRY(
        ioctl(heap_fd, DMA_HEAP_IOCTL_ALLOC, &heap_data));
    if (ret < 0) {
        PLOG(ERROR) << "Unable to allocate from DMA-BUF heap: "
                    << heap_name;
        return ret;
    }

    if (heap_data.fd >= 0) {
        const std::string& name = buf_name.empty() ? heap_name : buf_name;
        if (BufferAllocator::DmabufSetName(heap_data.fd, name))
            PLOG(WARNING) << "Unable to name DMA buffer: " << name;
    }

    return heap_data.fd;  // Returns a DMA-BUF file descriptor
}
```

### 8.5.4 Gralloc: The Graphics Memory Allocator HAL

The Gralloc (Graphics Allocation) HAL sits above ION/DMA-BUF and provides the standardized
interface for allocating graphics buffers. It has evolved through multiple versions:

```c
// frameworks/native/libs/ui/GraphicBufferMapper.cpp (lines 69-93)
GraphicBufferMapper::GraphicBufferMapper() {
    mMapper = std::make_unique<const Gralloc5Mapper>();
    if (mMapper->isLoaded()) {
        mMapperVersion = Version::GRALLOC_5;
        return;
    }
    mMapper = std::make_unique<const Gralloc4Mapper>();
    if (mMapper->isLoaded()) {
        mMapperVersion = Version::GRALLOC_4;
        return;
    }
    if (!requireMapper4()) {
        mMapper = std::make_unique<const Gralloc3Mapper>();
        if (mMapper->isLoaded()) {
            mMapperVersion = Version::GRALLOC_3;
            return;
        }
        mMapper = std::make_unique<const Gralloc2Mapper>();
        if (mMapper->isLoaded()) {
            mMapperVersion = Version::GRALLOC_2;
            return;
        }
    }

    LOG_ALWAYS_FATAL("gralloc-mapper is missing");
}
```

The `requireMapper4()` guard (`android_get_device_api_level() >= 36 &&
flags::require_gralloc4_or_newer()`) means that on API level 36+ devices with the
`require_gralloc4_or_newer` flag enabled, the Gralloc 2/3 fallbacks are skipped entirely.
Only Gralloc 4 and 5 are considered.

The `GraphicBufferAllocator` selects the matching allocator implementation:

```c
// frameworks/native/libs/ui/GraphicBufferAllocator.cpp (lines 54-76)
GraphicBufferAllocator::GraphicBufferAllocator()
    : mMapper(GraphicBufferMapper::getInstance()) {
    switch (mMapper.getMapperVersion()) {
        case GraphicBufferMapper::GRALLOC_5:
            mAllocator = std::make_unique<const Gralloc5Allocator>(
                reinterpret_cast<const Gralloc5Mapper&>(
                    mMapper.getGrallocMapper()));
            break;
        case GraphicBufferMapper::GRALLOC_4:
            mAllocator = std::make_unique<const Gralloc4Allocator>(/*...*/);
            break;
        case GraphicBufferMapper::GRALLOC_3:
            mAllocator = std::make_unique<const Gralloc3Allocator>(/*...*/);
            break;
        case GraphicBufferMapper::GRALLOC_2:
            mAllocator = std::make_unique<const Gralloc2Allocator>(/*...*/);
            break;
    }
}
```

### 8.5.5 GraphicBuffer Lifecycle

```mermaid
sequenceDiagram
    participant App as Application
    participant SF as SurfaceFlinger
    participant GBA as GraphicBuffer Allocator
    participant Gralloc as Gralloc HAL
    participant DMA as DMA-BUF Heap / ION

    App->>SF: dequeueBuffer()
    SF->>GBA: allocate(w, h, format, usage)
    GBA->>Gralloc: allocate()
    Gralloc->>DMA: ioctl(DMA_HEAP_IOCTL_ALLOC)
    DMA-->>Gralloc: DMA-BUF fd
    Gralloc-->>GBA: buffer_handle_t + stride
    GBA-->>SF: GraphicBuffer
    SF-->>App: buffer slot

    App->>App: lock() + render + unlock()
    App->>SF: queueBuffer()
    SF->>SF: Compose with GPU/HWC
    SF->>App: releaseBuffer()

    Note over GBA: Buffer tracked in sAllocList<br/>with alloc_rec_t metadata
```

The allocator maintains a global allocation list for debugging:

```c
// frameworks/native/libs/ui/GraphicBufferAllocator.cpp (lines 89-111)
void GraphicBufferAllocator::dump(std::string& result, bool less) const {
    Mutex::Autolock _l(sLock);
    KeyedVector<buffer_handle_t, alloc_rec_t>& list(sAllocList);
    uint64_t total = 0;
    result.append("GraphicBufferAllocator buffers:\n");
    StringAppendF(&result,
        "%18s | %12s | %18s | %s | %8s | %10s | %s\n",
        "Handle", "Size", "W (Stride) x H",
        "Layers", "Format", "Usage", "Requestor");
    for (size_t i = 0; i < count; i++) {
        const alloc_rec_t& rec(list.valueAt(i));
        // ... format and print each allocation
        total += rec.size;
    }
    StringAppendF(&result,
        "Total allocated by GraphicBufferAllocator (estimate): "
        "%.2f KB\n", static_cast<double>(total) / 1024.0);
}
```

This dump is accessible via `adb shell dumpsys SurfaceFlinger` and shows all outstanding
graphics buffer allocations.

### 8.5.6 HardwareBuffer: The NDK Interface

For NDK developers, `AHardwareBuffer` provides the public API for allocating graphics buffers:

```c
// frameworks/native/libs/ui/include/ui/GraphicBuffer.h
class GraphicBuffer {
    AHB_CONVERSION static GraphicBuffer* fromAHardwareBuffer(AHardwareBuffer*);
    AHB_CONVERSION AHardwareBuffer* toAHardwareBuffer();
};
```

Key usage flags that affect allocation:

| Flag | Value | Description |
|---|---|---|
| `AHARDWAREBUFFER_USAGE_CPU_READ_*` | NEVER/RARELY/OFTEN, mask `0xF` | How often the CPU reads the buffer |
| `AHARDWAREBUFFER_USAGE_CPU_WRITE_*` | NEVER/RARELY/OFTEN, mask `0xF << 4` | How often the CPU writes the buffer |
| `AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE` | | GPU texture sampling |
| `AHARDWAREBUFFER_USAGE_GPU_COLOR_OUTPUT` | | GPU render target |
| `AHARDWAREBUFFER_USAGE_COMPOSER_OVERLAY` | | Hardware composer overlay |
| `AHARDWAREBUFFER_USAGE_VIDEO_ENCODE` | | Video encoder input |
| `AHARDWAREBUFFER_USAGE_CAMERA_WRITE` | | Camera output buffer (VNDK-only: defined in `vndk/hardware_buffer.h`, not the public NDK header) |
| `AHARDWAREBUFFER_USAGE_PROTECTED_CONTENT` | | DRM-protected content |

The DMA-BUF allocator can route allocations to different heaps based on these flags:

```c
// system/memory/libdmabufheap/BufferAllocator.cpp (lines 147-173, abbreviated)
int BufferAllocator::AllocSystem(bool cpu_access_needed, size_t len,
                                 const std::string& buf_name,
                                 unsigned int heap_flags) {
    if (!cpu_access_needed) {
        // Try uncached heap first for non-CPU buffers
        static bool uncached_support = [this]() -> bool {
            auto heaps = this->GetDmabufHeapList();
            return (heaps.find(kDmabufSystemUncachedHeapName)
                    != heaps.end());
        }();

        if (uncached_support) {
            int fd = OpenDmabufHeap(kDmabufSystemUncachedHeapName);
            return (fd < 0) ? fd
                            : DmabufAllocInternal(kDmabufSystemUncachedHeapName,
                                                  len, fd, buf_name);
        }
    }
    // Fall back to cached system heap
    return Alloc(kDmabufSystemHeapName, len, buf_name, heap_flags);
}
```

### 8.5.7 DMA-BUF Sync and Cache Coherency

When the CPU and hardware accelerators share memory, cache coherency must be managed explicitly:

```c
// system/memory/libdmabufheap/BufferAllocator.cpp (lines 185-191)
int BufferAllocator::DoSync(unsigned int dmabuf_fd, bool start,
                            SyncType sync_type) {
    struct dma_buf_sync sync = {
        .flags = (start ? DMA_BUF_SYNC_START : DMA_BUF_SYNC_END) |
                 static_cast<uint64_t>(sync_type),
    };
    return TEMP_FAILURE_RETRY(
        ioctl(dmabuf_fd, DMA_BUF_IOCTL_SYNC, &sync));
}
```

There is no ION fallback here any more. With the ION removal (Section 8.5.9), the sync path is a
single `DMA_BUF_IOCTL_SYNC` ioctl. The old `CustomCpuSyncLegacyIon` overloads simply forward
to this function.

The sync protocol:

1. **Before CPU access**: `CpuSyncStart()` -- invalidates caches so CPU sees hardware's writes.
2. **After CPU access**: `CpuSyncEnd()` -- flushes caches so hardware sees CPU's writes.

```mermaid
sequenceDiagram
    participant CPU
    participant Cache as CPU Cache
    participant RAM as Physical Memory
    participant GPU

    Note over GPU,RAM: GPU renders to buffer
    GPU->>RAM: Write pixel data

    CPU->>Cache: CpuSyncStart(READ)
    Note over Cache: Invalidate cache lines<br/>for this buffer

    CPU->>RAM: Read pixel data (cache miss)
    RAM-->>Cache: Load fresh data
    Cache-->>CPU: Return pixels

    CPU->>CPU: Process pixels
    CPU->>Cache: Write modified pixels

    CPU->>Cache: CpuSyncEnd(WRITE)
    Note over Cache: Flush dirty cache lines
    Cache->>RAM: Write back modified data

    Note over GPU,RAM: GPU can now read<br/>CPU's modifications
```

### 8.5.8 GPU Memory Tracking

lmkd tracks GPU memory usage through a BPF map:

```c
// system/memory/lmkd/lmkd.cpp (read_gpu_total_kb, from line 1834)
static int64_t read_gpu_total_kb() {
    static android::base::unique_fd fd(
        android::bpf::mapRetrieveRO(
            "/sys/fs/bpf/map_gpuMem_gpu_mem_total_map"));
    static constexpr uint64_t kBpfKeyGpuTotalUsage = 0;
    uint64_t value;

    if (!fd.ok()) return 0;

    return android::bpf::findMapEntry(fd, &kBpfKeyGpuTotalUsage, &value)
        ? 0
        : (int32_t)(value / 1024);
}
```

A GPU memory tracking BPF program maintains this BPF map. The program hooks into the GPU driver's
allocation and deallocation paths and provides the total GPU memory usage. lmkd needs no
vendor-specific code for this.

The BPF map gives lmkd a *system-wide* total, but it cannot attribute graphics memory to a
particular process. Much of a process's GPU and graphics-buffer memory lives in driver-private
allocations that never appear in that process's `/proc/<pid>/smaps`. A naive PSS sum therefore
under-counts graphics-heavy apps.

`libmemtrack` (`system/memory/libmemtrack/memtrack.cpp:56-74,134-199`) fills the gap. It is a thin
client of the `IMemtrack` AIDL HAL
(`hardware/interfaces/memtrack/aidl/android/hardware/memtrack/IMemtrack.aidl:68-116`, marked
`@VintfStability`). A caller fills a `memtrack_proc` handle with `memtrack_proc_get(pid)` and reads
back per-process `GRAPHICS`, `GL`, and `OTHER` totals.

Internally the library binds to the `memtrack.proxy` service (`MemtrackProxy` in
`frameworks/native/services/memtrackproxy/MemtrackProxy.cpp:44-128`). `MemtrackProxy` connects to
the vendor `IMemtrack/default` instance (`MemtrackProxy.cpp:45-52`) and enforces UID checks so only
`AID_SYSTEM`, `AID_ROOT`, or `AID_SHELL` can query other PIDs (`MemtrackProxy.cpp:55-81`). For each
process, `libmemtrack` calls `IMemtrack::getMemory()` (`IMemtrack.aidl:97`) across all five
`MemtrackType` values (`MemtrackType.aidl:24-30`: `OTHER`, `GL`, `GRAPHICS`, `MULTIMEDIA`, and
`CAMERA`). Each returned `MemtrackRecord` (`MemtrackRecord.aidl:24-40`) carries `sizeInBytes` and
flag bits; `memtrack_proc_graphics_pss()` and `memtrack_proc_gl_pss()` (`memtrack.cpp:174-192`)
filter for `MemtrackRecord::FLAG_SMAPS_UNACCOUNTED` (`MemtrackRecord.aidl:27`) so `dumpsys meminfo`
avoids double-counting `/proc/<pid>/smaps`.

Meanwhile, `memtrack_proc_other_total()`
(`memtrack.cpp:194-199`) aggregates `MULTIMEDIA`, `CAMERA`, and `OTHER` records, and
`getGpuDeviceInfo()` (`IMemtrack.aidl:115`) enumerates sysfs GPU devices. The JNI layer
(`frameworks/base/core/jni/android_os_Debug.cpp`) calls `memtrack_proc_get()` to add this
graphics memory to each process report. This produces the `GL mtrack` line shown in Section 8.7.1.

### 8.5.9 ION Removal in Android 17

Android 17 removes ION as a supported allocator. `libdmabufheap` (commit "libdmabufheap: Remove
most ION support") drops every ION code path. `BufferAllocator` no longer opens `/dev/ion`. The
`kIonDevice` and `kIonSystemHeapName` constants are gone from `BufferAllocator.cpp`, and allocation
goes straight to `/dev/dma_heap/`. The ION-shaped entry points stay in the header only to keep the
ABI stable for prebuilts; they are marked deprecated and do nothing useful:

```cpp
// system/memory/libdmabufheap/BufferAllocator.cpp
[[deprecated("ION support is removed. Retained for binary compatibility.")]]
bool BufferAllocator::CheckIonSupport() {
    return false;
}

[[deprecated("ION support is removed. Retained for binary compatibility.")]]
int BufferAllocator::MapNameToIonHeap(const std::string&, const std::string&, unsigned int,
                                      unsigned int, unsigned int) {
    /* If ION support is not detected, ignore the mappings */
    return 0;
}
```

`CheckIonSupport()` returns `false`, `MapNameToIonHeap()` is a no-op, and the legacy alignment and
`CustomCpuSyncLegacyIon` overloads forward to their DMA-BUF-only equivalents. The header
(`system/memory/libdmabufheap/include/BufferAllocator/BufferAllocator.h`) marks the retained
`ion_fd_` field and the `ion_heap_data`/`IonHeapConfig` structs `[[deprecated("Retained for ABI
compatibility for GRF")]]`, so they occupy space in the object but are never populated.

For vendors this means a device must ship DMA-BUF heaps. Each buffer pool that used to be an ION
heap needs a matching `/dev/dma_heap/<name>` node. The node is registered through the kernel's
`dma-buf` heap framework (system, CMA, and vendor-specific heaps), not through the old ION heap
registration. The
heap flag and alignment properties that `MapNameToIonHeap()` used to carry have no replacement --
they were ION-specific and are simply gone.

The `/vendor/etc/dma_heap.json` file added alongside
this change (`system/memory/libdmabufheap/configs/schema.proto`) is something different. It is an
NPU/heap compatibility matrix that maps each `/dev/dma_heap/<name>` device to the NPU device
numbers and buffer types it can serve. The separate `libdma_heap_config_rust` (Rust,
crate `dma_heap_config`) and `libdma_heap_config_proto` (C++) libraries consume it.
`BufferAllocator` itself never reads it.

`system/memory/libion/` still ships as a shared library, but only for ABI compatibility. Every
function in it is a stub (each returns -1, and the two `ion_is_*` predicates return 0), and the
library never opens `/dev/ion`. Calling libion therefore cannot touch the ION driver at all. A
vendor blob would have to open `/dev/ion` itself, and that in turn depends on a kernel that still
builds the ION driver. The Android 17 reference configs do not enable `CONFIG_ION`;
the only `CONFIG_ION=y` lines left in the tree are the old `kernel/configs/s/` (Android 12)
recommended configs.

---

## 8.6 Ashmem and Memfd

Anonymous shared memory (ashmem) and memfd are mechanisms for creating shared memory regions
that can be passed between processes, typically via Binder.

### 8.6.1 Ashmem (Android Shared Memory)

Ashmem was Android's original shared memory mechanism, implemented as a kernel driver at
`drivers/staging/android/ashmem.c`. It provides:

- **Named regions**: Each region has a name visible in `/proc/[pid]/maps` for debugging.
- **Pinning/unpinning**: Regions can be unpinned to allow the kernel to reclaim their memory
  under pressure, and re-pinned when needed.
- **Size-based allocation**: Unlike POSIX shared memory, ashmem regions can be resized.

The typical usage pattern:

```c
// Traditional ashmem usage (deprecated in favor of memfd)
#include <linux/ashmem.h>

int fd = open("/dev/ashmem", O_RDWR);
ioctl(fd, ASHMEM_SET_NAME, "my-shared-region");
ioctl(fd, ASHMEM_SET_SIZE, 4096);
void* ptr = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);

// Pin/unpin for memory pressure response
struct ashmem_pin pin = { .offset = 0, .len = 0 };  // entire region
ioctl(fd, ASHMEM_UNPIN, &pin);   // Allow kernel to reclaim
ioctl(fd, ASHMEM_PIN, &pin);     // Re-pin before access
// Returns ASHMEM_WAS_PURGED if data was reclaimed
```

### 8.6.2 Memfd: The Modern Replacement

Android has been transitioning from ashmem to `memfd_create()`, a standard Linux system call
that creates anonymous file descriptors backed by the tmpfs filesystem. Memfd offers several
advantages:

- **Upstream kernel support**: No need for Android-specific kernel patches.
- **Sealing**: `fcntl(fd, F_ADD_SEALS, ...)` can make regions read-only or prevent resizing.
- **Better security**: File descriptor-based sharing works naturally with seccomp and SELinux.

```c
// Modern shared memory creation
#include <sys/mman.h>

int fd = memfd_create("my-shared-region", MFD_CLOEXEC | MFD_ALLOW_SEALING);
ftruncate(fd, 4096);
void* ptr = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);

// Seal to prevent modification after initialization
fcntl(fd, F_ADD_SEALS, F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_WRITE);
```

### 8.6.3 Shared Memory in Binder

Shared memory is critical for Binder IPC when transferring large data. The typical pattern:

```mermaid
sequenceDiagram
    participant A as Process A
    participant Binder as Binder Driver
    participant B as Process B

    A->>A: memfd_create("data")
    A->>A: mmap() + write data
    A->>Binder: Send fd via Binder transaction<br/>(BINDER_TYPE_FD)
    Binder->>B: Deliver fd (new fd number)
    B->>B: mmap(received_fd)
    B->>B: Read shared data

    Note over A,B: Both processes now have<br/>read access to same<br/>physical pages
```

### 8.6.4 SharedMemory Java API

The `android.os.SharedMemory` class wraps memfd for Java code:

```java
// Create shared memory
SharedMemory shm = SharedMemory.create("my-region", 4096);
ByteBuffer buffer = shm.mapReadWrite();
buffer.putInt(42);
shm.setProtect(OsConstants.PROT_READ); // Make read-only

// Pass to another process via Binder (implements Parcelable)
parcel.writeParcelable(shm, 0);
```

### 8.6.5 Purgeable Memory

One ashmem feature that memfd does not directly replace is purgeable memory. This is the ability to
unpin memory regions so the kernel can reclaim them under pressure. This pattern is important
for caches:

```mermaid
graph TD
    subgraph "Ashmem Purgeable Memory"
        Pinned["PINNED state<br/>Memory in use<br/>Data guaranteed valid"]
        Unpinned["UNPINNED state<br/>Memory reclaimable<br/>Data may be purged"]
        Purged["PURGED state<br/>Memory reclaimed by kernel<br/>Data lost"]
    end

    Pinned -->|"ASHMEM_UNPIN"| Unpinned
    Unpinned -->|"ASHMEM_PIN<br/>(success)"| Pinned
    Unpinned -->|"Kernel reclaim<br/>(memory pressure)"| Purged
    Purged -->|"ASHMEM_PIN<br/>(returns WAS_PURGED)"| Pinned
```

For memfd-based replacements, Android provides `ASharedMemory_setProt()` through the NDK, and
the framework handles purgeability through explicit cache management rather than kernel-assisted
unpinning.

### 8.6.6 Memory Accounting for Shared Regions

Shared memory presents accounting challenges:

- **PSS (Proportional Set Size)**: Shared pages are divided equally among all processes mapping
  them. A 4 KB page mapped by 4 processes contributes 1 KB to each process's PSS.
- **RSS (Resident Set Size)**: Each process counts the full page in its RSS.
- **USS (Unique Set Size)**: Only pages exclusively mapped by one process.

The `dumpsys meminfo` output shows these distinctions for each process.

### 8.6.7 Comparing Ashmem and Memfd

| Feature | Ashmem | Memfd |
|---|---|---|
| **Kernel support** | Android-specific driver | Upstream Linux syscall |
| **Creation** | `open("/dev/ashmem")` + ioctl | `memfd_create()` |
| **Naming** | `ASHMEM_SET_NAME` ioctl | Name in `memfd_create()` arg |
| **Sizing** | `ASHMEM_SET_SIZE` ioctl | `ftruncate()` |
| **Sealing** | Not supported | `F_SEAL_*` via `fcntl()` |
| **Purgeable** | `ASHMEM_PIN`/`ASHMEM_UNPIN` | Not directly supported |
| **SELinux** | Custom policy rules | Standard file descriptor policy |
| **seccomp** | Requires ioctl allowlist | Standard syscall filtering |
| **Availability** | All Android versions | Vendor API level 202604+ with `memfd_class` sepolicy capability |
| **NDK API** | `ASharedMemory_create()` | `ASharedMemory_create()` (routes to memfd only when gated in) |
| **Binder transport** | Via `BINDER_TYPE_FD` | Via `BINDER_TYPE_FD` |

The switch is gated in `system/core/libcutils/ashmem-dev.cpp`: `ASharedMemory_create()` calls
into `ashmem_create_region()`, which picks memfd over `/dev/ashmem` only when `__use_memfd()`
passes. The check has three conditions. The kernel/sepolicy must support the `memfd_class`
capability. The device must have `ro.vendor.api_level >= 202604`. The app must target SDK 37 or
higher (or memfd is forced via `sys.use_memfd=true`). On anything older, the call still falls back to `/dev/ashmem`.

In Android 17 QPR2, `is_memfd_fd()` (`system/core/libcutils/ashmem-dev.cpp:197-218`) tightens
validation of incoming memfd descriptors. It calls `fcntl(fd, F_GET_SEALS)` and requires both
`F_SEAL_GROW` and `F_SEAL_SHRINK` to be set. Unsealed memfds are rejected by `ashmem_valid()` so
a peer cannot resize a shared region while another process reads it.

### 8.6.8 Memory Mapping Patterns

The choice of mmap flags significantly affects memory behavior:

```mermaid
graph TD
    subgraph "mmap Flag Combinations"
        subgraph "MAP_PRIVATE + MAP_ANONYMOUS"
            PA["Private anonymous<br/>- Heap memory (malloc)<br/>- Thread stacks<br/>- CoW on fork"]
        end

        subgraph "MAP_SHARED + MAP_ANONYMOUS"
            SA["Shared anonymous<br/>- fork-shared scratch regions<br/>- Inherited across fork<br/>- Visible in both processes"]
        end

        subgraph "MAP_PRIVATE + file-backed"
            PF["Private file mapping<br/>- .so text/data sections<br/>- DEX/OAT files<br/>- CoW: modifications are private"]
        end

        subgraph "MAP_SHARED + file-backed"
            SF["Shared file mapping<br/>- File I/O (mmap'd files)<br/>- ashmem/memfd regions<br/>- Binder shared memory<br/>- Writes visible to all mappers"]
        end
    end

    PA -->|"Swap to zRAM"| zRAM["zRAM<br/>(compressed swap)"]
    SA -->|"Swap to zRAM"| zRAM
    PF -->|"Evict (re-read from file)"| PageCache["Page cache"]
    SF -->|"Write back to file"| Disk["Disk/Flash"]
```

---

## 8.7 Memory Profiling

Android provides a comprehensive set of tools for analyzing memory usage at various levels of
detail, from high-level per-app summaries to individual allocation backtraces.

### 8.7.1 dumpsys meminfo

The primary tool for quick memory analysis:

```shell
# System-wide memory summary
adb shell dumpsys meminfo

# Per-process detailed breakdown
adb shell dumpsys meminfo <package-name-or-pid>
```

Sample output structure:

```
Applications Memory Usage (in Kilobytes):
Uptime: 12345678 Realtime: 12345678

** MEMINFO in pid 1234 [com.example.app] **
                   Pss  Private  Private  SwapPss   Rss
                 Total    Dirty    Clean    Dirty  Total
                ------   ------   ------   ------  ------
  Native Heap    12345    12300       45      234   15678
  Dalvik Heap     8765     8700       65      123   12345
  Dalvik Other    1234     1200       34        0    2345
        Stack      234      234        0        0     512
       Ashmem       56       56        0        0     100
    Other dev        8        0        8        0      16
     .so mmap     3456      100     2000        0    8000
    .jar mmap        0        0        0        0       0
    .apk mmap     1234        0     1234        0    5000
    .ttf mmap      234        0      234        0     500
    .dex mmap     2345       56     2289        0    3456
    .oat mmap      567        0      567        0    1234
    .art mmap     1234      800      434        0    3456
   Other mmap      456      100      356        0    1000
    GL mtrack    15000    15000        0        0   15000
      Unknown     2345     2300       45        0    4567
        TOTAL    50069    41046     7311      357   73189
```

Key columns:

- **Pss Total**: Proportional Set Size -- the most accurate measure of a process's memory impact.
- **Private Dirty**: Pages modified by this process that cannot be shared.
- **Private Clean**: Unmodified private pages (e.g., code loaded from APK).
- **SwapPss Dirty**: Proportional swap usage.
- **Rss Total**: Total pages mapped (includes shared pages at full count).

### 8.7.2 procstats

The `procstats` service tracks per-process memory usage over time, useful for identifying
long-term trends and background memory leaks:

```shell
# Current process stats
adb shell dumpsys procstats

# Last 3 hours
adb shell dumpsys procstats --hours 3

# CSV output for analysis
adb shell dumpsys procstats --csv
```

procstats categorizes processes into states (foreground, background, cached, etc.) and tracks
PSS in each state. The output includes min/average/max PSS for each process across its various
states, enabling identification of processes that gradually increase memory usage.

### 8.7.3 heapprofd (Perfetto Native Heap Profiling)

`heapprofd` is a system daemon (started by init as the `heapprofd` service running
`/system/bin/heapprofd`; see `external/perfetto/heapprofd.rc`) that captures allocation
backtraces with minimal overhead. The target process only hosts a small client library that
talks to the daemon, which integrates with Perfetto for trace collection:

```shell
# Profile a running process
adb shell perfetto \
  -c - --txt \
  -o /data/misc/perfetto-traces/heap.perfetto-trace <<EOF
buffers: {
    size_kb: 65536
    fill_policy: RING_BUFFER
}
data_sources: {
    config {
        name: "android.heapprofd"
        target_buffer: 0
        heapprofd_config {
            sampling_interval_bytes: 4096
            process_cmdline: "com.example.app"
            continuous_dump_config {
                dump_phase_ms: 0
                dump_interval_ms: 10000
            }
        }
    }
}
duration_ms: 30000
EOF
```

heapprofd works by:

1. **Intercepting malloc/free**: Uses a shared library preloaded into the target process.
2. **Sampling**: Not every allocation is recorded; only one in every N bytes (configurable).
3. **Stack unwinding**: Captures the full call stack at the allocation point using `libunwindstack` (`system/unwinding/libunwindstack/`).
4. **Streaming to Perfetto**: Results are written to the Perfetto tracing infrastructure.

For details on how `libunwindstack` resolves ELF frames and symbol tables across `/proc/<pid>/maps`, see **Chapter 58 (Debugging Tools)** and Section 8.7.11.

The output can be visualized in [Perfetto UI](https://ui.perfetto.dev/) with flamegraphs showing
allocation hotspots.

### 8.7.4 showmap

`showmap` provides a detailed view of a process's memory mappings, built on top of
`/proc/[pid]/smaps`:

**Source**: `system/memory/libmeminfo/tools/showmap.cpp`

```shell
# Show all mappings
adb shell showmap <pid>

# Output format
#  virtual                          shared   shared  private  private
#     size      RSS      PSS    clean    dirty    clean    dirty  # object
# -------- -------- -------- -------- -------- -------- -------- ----
#    12288     4096     1024     2048     1024      512      512  [anon:libc_malloc]
```

The related tools in `system/memory/libmeminfo/tools/`:

| Tool | Purpose |
|---|---|
| `showmap.cpp` | Per-mapping memory breakdown |
| `procmem.cpp` | Process memory summary |
| `procrank.cpp` | Rank processes by memory usage |
| `librank.cpp` | Rank shared libraries by memory consumption |
| `wsstop.cpp` | Working set size tracking |
| `cachestat.rs` | Rust CLI wrapping Linux `cachestat(2)` for per-file page-cache state |

Android 17 QPR2 adds `cachestat` (`system/memory/libmeminfo/tools/cachestat.rs:15-57`, built in
`system/memory/libmeminfo/tools/Android.bp:120-140`). It invokes `__NR_cachestat` over an entire
file and prints five page-cache counters: `nr_cache`, `nr_dirty`, `nr_writeback`, `nr_evicted`,
and `nr_recently_evicted`.

### 8.7.5 libmemunreachable: Native Leak Detection

`libmemunreachable` is a runtime leak detector for native (C/C++) code. It works by performing
a conservative garbage collection pass over a process's heap.

**Source**: `system/memory/libmemunreachable/`

The detection algorithm (`system/memory/libmemunreachable/MemUnreachable.cpp`):

```c++
// system/memory/libmemunreachable/MemUnreachable.cpp (lines 53-75)
class MemUnreachable {
public:
    MemUnreachable(pid_t pid, Allocator<void> allocator)
        : pid_(pid), allocator_(allocator), heap_walker_(allocator_) {}

    bool CollectAllocations(
        const allocator::vector<ThreadInfo>& threads,
        const allocator::vector<Mapping>& mappings,
        const allocator::vector<uintptr_t>& refs);

    bool GetUnreachableMemory(
        allocator::vector<Leak>& leaks, size_t limit,
        size_t* num_leaks, size_t* leak_bytes);
};
```

The detection process:

#### libmemunreachable heap walk flow

```mermaid
flowchart TD
    A[GetUnreachableMemory called] --> B[Create PtracerThread]
    B --> C["Ptrace all threads<br/>in target process"]
    C --> D["Capture thread registers<br/>and stack contents"]
    D --> E[Snapshot /proc/pid/maps]
    E --> F[Get Binder references]
    F --> G[Fork heap walker process]

    subgraph "Heap Walker (child process)"
        G --> H["Enumerate all heap allocations<br/>via malloc_iterate"]
        H --> I["Mark roots:<br/>- Global variables<br/>- Thread stacks<br/>- Thread registers<br/>- Binder references"]
        I --> J["Walk heap: for each root,<br/>scan for pointers to allocations"]
        J --> K["Unreachable = allocations<br/>not reachable from any root"]
        K --> L["Fold similar leaks<br/>by backtrace"]
        L --> M[Send results via pipe]
    end

    M --> N[Receive leak report]
```

The code recognizes different mapping types for accurate root identification:

```c++
// system/memory/libmemunreachable/MemUnreachable.cpp (lines 256-277)
// Heap mappings (potential leaks)
if (mapping_name == "[anon:libc_malloc]" ||
    StartsWith(mapping_name, "[anon:scudo:") ||
    StartsWith(mapping_name, "[anon:GWP-ASan")) {
    heap_mappings.emplace_back(*it);
}
// Dalvik heap (global roots)
else if (has_prefix(mapping_name, "[anon:dalvik-")) {
    globals_mappings.emplace_back(*it);
}
// Thread stacks
else if (has_prefix(mapping_name, "[stack")) {
    stack_mappings.emplace_back(*it);
}
```

Usage from the command line:

```shell
# Dump unreachable memory for a process
adb shell dumpsys -t 600 meminfo --unreachable <pid>

# Programmatic usage in native code
#include <memunreachable/memunreachable.h>
android::UnreachableMemoryInfo info;
android::GetUnreachableMemory(info, 100);
ALOGE("%s", info.ToString(true).c_str());
```

### 8.7.6 Memory Profiling Decision Tree

Choosing the right tool depends on what you are investigating:

#### Memory profiling tool decision tree

```mermaid
flowchart TD
    Start["Memory Issue<br/>Detected"] --> Q1{"What kind<br/>of issue?"}

    Q1 -->|"High overall<br/>memory usage"| DumpSys["dumpsys meminfo<br/>(system-wide overview)"]
    Q1 -->|"Single app<br/>using too much"| AppDebug["dumpsys meminfo {pkg}<br/>(per-app breakdown)"]
    Q1 -->|"Gradual memory<br/>increase over time"| ProcStats["procstats<br/>(long-term trends)"]
    Q1 -->|"Native memory<br/>leak"| NativeLeak["heapprofd via Perfetto<br/>(allocation backtraces)"]
    Q1 -->|"Java/Kotlin<br/>memory leak"| JavaLeak["Android Studio Profiler<br/>or hprof dump"]
    Q1 -->|"Unreachable native<br/>allocations"| Unreachable["libmemunreachable<br/>(conservative GC scan)"]
    Q1 -->|"Graphics buffer<br/>leak"| GraphicsLeak["dumpsys SurfaceFlinger<br/>+ dumpsys gpu"]
    Q1 -->|"Per-mapping<br/>breakdown"| ShowMap["showmap {pid}<br/>(smaps analysis)"]
    Q1 -->|"Real-time system<br/>monitoring"| Perfetto["Perfetto trace<br/>(sys_stats + process_stats)"]
    Q1 -->|"Shared library<br/>memory impact"| LibRank["librank<br/>(library memory ranking)"]

    DumpSys --> Narrow["Identify problematic<br/>process"]
    Narrow --> AppDebug
    AppDebug --> Q2{"Native or<br/>managed heap?"}
    Q2 -->|Native| NativeLeak
    Q2 -->|Managed| JavaLeak

    style NativeLeak fill:#4488cc,color:#fff
    style JavaLeak fill:#4488cc,color:#fff
    style Unreachable fill:#4488cc,color:#fff
```

### 8.7.7 Understanding Memory Metrics

The various memory metrics can be confusing. Here is a precise definition of each:

```mermaid
graph TD
    subgraph "Memory Metric Relationships"
        VSS["VSS (Virtual Set Size)<br/>Total virtual address space<br/>= All mapped regions<br/>Includes unmapped reservations"]

        RSS["RSS (Resident Set Size)<br/>Pages physically in RAM<br/>Includes shared pages<br/>at full count"]

        PSS["PSS (Proportional Set Size)<br/>Private pages at full count<br/>+ Shared pages divided<br/>among mapping processes"]

        USS["USS (Unique Set Size)<br/>Only private pages<br/>= Private Clean + Private Dirty"]

        SwapPSS["SwapPSS<br/>Proportional swap usage<br/>Same as PSS but for<br/>swapped-out pages"]
    end

    VSS -->|"Minus unmapped<br/>+ demand-paged"| RSS
    RSS -->|"Shared pages<br/>proportionally counted"| PSS
    PSS -->|"Minus shared<br/>pages entirely"| USS

    style PSS fill:#44cc44,color:#000
```

**PSS is the recommended metric** for comparing memory usage between processes because it
properly accounts for shared memory without double-counting.

| Metric | Best For | Limitation |
|---|---|---|
| **VSS** | Detecting address space exhaustion | Hugely overestimates actual memory use |
| **RSS** | Instantaneous physical memory use | Double-counts shared pages |
| **PSS** | Fair comparison between processes | Slow to compute (requires smaps) |
| **USS** | Understanding private memory cost | Ignores shared memory entirely |
| **SwapPSS** | Understanding total memory impact | Only available on newer kernels |

### 8.7.8 Reading dumpsys meminfo Output

A detailed walkthrough of interpreting `dumpsys meminfo` output for a single process:

```
** MEMINFO in pid 1234 [com.example.app] **
                   Pss  Private  Private  SwapPss   Rss
                 Total    Dirty    Clean    Dirty  Total
                ------   ------   ------   ------  ------
  Native Heap    12345    12300       45      234   15678
```

- **Native Heap**: Memory allocated via `malloc()`, `new`, etc. in native code.
  - `Private Dirty`: Modified heap pages (the "real cost" of native allocations).
  - `Private Clean`: Rarely seen for heap; would indicate copy-on-write pages not yet modified.
  - `SwapPss Dirty`: Heap pages that have been swapped to zRAM.

```
  Dalvik Heap     8765     8700       65      123   12345
```

- **Dalvik Heap**: ART's managed heap for Java/Kotlin objects.
  - High `Private Dirty` indicates many live objects.
  - `SwapPss` shows objects that ART's GC did not collect but the kernel swapped out.

```
  .so mmap     3456      100     2000        0    8000
```

- **.so mmap**: Shared library mappings.
  - `Private Clean` (2000): Library code pages loaded into this process's private address space.
  - `Private Dirty` (100): Modified library data (globals, writable data sections).
  - High `Rss` but low `Pss` indicates good sharing with other processes.

```
  .dex mmap     2345       56     2289        0    3456
```

- **.dex mmap**: DEX file mappings (app code).
  - Mostly `Private Clean`: code pages loaded from the APK.
  - These pages are backed by the APK file and can be evicted without swapping.

```
        TOTAL    50069    41046     7311      357   73189
```

- **TOTAL**: Sum of all categories.
  - **Key insight**: `Private Dirty` (41046) is the process's irreducible memory footprint.
  - `Private Clean` (7311) can be reclaimed by evicting and re-reading from backing files.
  - `SwapPss` (357) represents additional memory consumed in zRAM.

### 8.7.9 Perfetto Memory Counters

Perfetto provides system-wide memory tracking through its `linux.process_stats` and
`linux.sys_stats` data sources:

```shell
# Collect memory counters with Perfetto
adb shell perfetto \
  -c - --txt \
  -o /data/misc/perfetto-traces/mem.perfetto-trace <<EOF
buffers: { size_kb: 32768 }
data_sources: {
    config {
        name: "linux.process_stats"
        target_buffer: 0
        process_stats_config {
            scan_all_processes_on_start: true
            proc_stats_poll_ms: 1000
        }
    }
}
data_sources: {
    config {
        name: "linux.sys_stats"
        target_buffer: 0
        sys_stats_config {
            meminfo_period_ms: 1000
            meminfo_counters: MEMINFO_MEM_FREE
            meminfo_counters: MEMINFO_CACHED
            meminfo_counters: MEMINFO_SWAP_FREE
            vmstat_period_ms: 1000
            vmstat_counters: VMSTAT_PGSCAN_KSWAPD
            vmstat_counters: VMSTAT_PGSCAN_DIRECT
        }
    }
}
duration_ms: 60000
EOF
```

### 8.7.10 /proc Filesystem Memory Files

The `/proc` filesystem exposes per-process and system-wide memory information:

| Path | Content |
|---|---|
| `/proc/meminfo` | System-wide memory statistics |
| `/proc/[pid]/status` | Process status including VmRSS, VmSwap |
| `/proc/[pid]/statm` | Process memory in pages (total, resident, shared, text, data) |
| `/proc/[pid]/maps` | Virtual memory mappings |
| `/proc/[pid]/smaps` | Detailed per-mapping statistics |
| `/proc/[pid]/smaps_rollup` | Aggregated smaps data (faster) |
| `/proc/[pid]/oom_score_adj` | OOM adjustment score |
| `/proc/[pid]/oom_score` | Kernel-computed OOM score |
| `/proc/vmstat` | Virtual memory statistics |
| `/proc/zoneinfo` | Per-zone memory information |
| `/proc/pressure/memory` | PSI memory pressure |
| `/proc/pressure/io` | PSI I/O pressure |
| `/proc/pressure/cpu` | PSI CPU pressure |

### 8.7.11 libprocinfo: The Canonical /proc Parser

Almost every tool in the preceding sections -- `showmap`, `procrank`, the `dumpsys meminfo` JNI
path, heapprofd's unwinder -- has to read the same handful of `/proc/<pid>` files. Each tool must
also turn the text of these files into structured records. Rather than each one re-implementing a brittle line parser, Android
centralizes that work in a small, header-heavy library, `libprocinfo`
(`system/libprocinfo/`). It is the canonical parser behind the `/proc/<pid>/{status,task,maps}`
files this chapter keeps referring to. Dozens of modules across the tree depend on it,
including `libmeminfo`, `libunwindstack`, `simpleperf`, `debuggerd`, and `init`.

The library exposes two headers in the `android::procinfo` namespace:

| Header | What it parses | Key API |
|---|---|---|
| `system/libprocinfo/include/procinfo/process.h` | `/proc/<tid>/status` and the `task/` directory | `GetProcessInfo()`, `GetProcessInfoFromProcPidFd()`, `GetProcessTids()` |
| `system/libprocinfo/include/procinfo/process_map.h` | `/proc/<pid>/maps` | `ReadProcessMaps()`, `ReadMapFile()`, `ReadMapFileAsyncSafe()`, `MappedFileSize()` |

`GetProcessInfo()` fills a `struct ProcessInfo` (name, state, pid/tid/ppid, uid/gid, and the
boot-relative `starttime`) from a single read of `status`. The `...FromProcPidFd` variant takes an
already-open `/proc/<pid>` directory fd. This lets a caller that has pinned a process (via a pidfd or an
`openat`) avoid a TOCTOU window on the pid. `GetProcessTids()` enumerates a process's threads by
listing its `task/` subdirectory.

The maps reader is the more interesting half. `ParseMapsFileLine()` decodes a single `maps` line
into start/end addresses, protection flags, page offset, inode, and the backing object's name.
`ReadProcessMaps()` drives it over an entire file and invokes a callback per mapping. Two
details matter for the rest of this chapter:

- **`ReadMapFileAsyncSafe()`** parses `maps` into a caller-supplied fixed buffer with no heap
  allocation. It is therefore safe to call from a signal handler or another context where the heap
  may be held or corrupt. It is built for in-process self-`maps` iteration while the allocator is
  locked. This is the `malloc_disable()` / `ReadMapFileAsyncSafe()` / `malloc_enable()` pattern,
  where reading `maps` through the *allocating* path would deadlock or skew the snapshot. In
  practice it has no production callers. Its only in-tree call sites are bionic's malloc-iterate
  tests (`bionic/tests/malloc_iterate_test.cpp`, which brackets the call exactly that way) and
  libprocinfo's own `process_map_test.cpp`.

    Crash tooling has a different shape. `debuggerd`
    and its `crash_dump` helper (Chapter 58) are a *separate* process that `PTRACE_SEIZE`s the target
    and reads its `maps` from the outside. `libunwindstack`
    (`system/unwinding/libunwindstack/Maps.cpp`) reads through the *allocating* `ReadMapFile()` /
    `ReadMapFileContent()` path. Both still build on `libprocinfo`, just not on the async-safe variant.

- **`MappedFileSize()`** returns how much of a mapping is actually backed by its file. The
  header notes this for builds with a page size larger than 4 KB. There, the old assumption that
  a file mapping is fully file-backed is more often false. Accounting tools must therefore clamp to the real file size
  to avoid charging (or faulting on) bytes past the end of the file. Section 8.11 covers the page
  size transition that makes this matter.

`MapInfo` also canonicalizes the `[anon:mt:...]` names that the kernel produces for MTE-globals
mappings (Section 8.9.2). It re-extracts the original page offset and basename, so downstream tools
report the real segment and not the anonymized blob. Because `libmeminfo`'s smaps reader sits
on top of these primitives, every PSS/RSS figure in `dumpsys meminfo` and `showmap` ultimately
flows through `libprocinfo`.

### 8.7.12 Kernel Memory Telemetry eBPF Programs (kernelstats)

Android 17 QPR2 adds a flag-gated set of eBPF memory-telemetry programs under
`system/bpfprogs/Android.bp:200-259`. The `kernel_telemetry_bpfs` phony group installs five
programs into `/system/etc/bpf/kernelstats/`. When `android.bpfprogs.flags.load_kernel_telemetry_bpf`
(`system/bpfprogs/progs.aconfig:32-37`) is enabled, `bpfloader`
(`system/bpf/loader/bpfloader.rs:910-925`) scans that directory and pins every `.bpf` object under
`/sys/fs/bpf/kernelstats/`.

All five programs share 32-bucket `log2` histogram helpers and `struct accumulator_value` from
`system/bpfprogs/include/bpf_telemetry.h:21-101`. Each program tracks a distinct kernel memory event:

| Program | Hook(s) | Metric recorded |
|---|---|---|
| `cmaAllocation.bpf` (`cmaAllocation.c`) | `tp_btf/cma_alloc_start`, `tp_btf/cma_alloc_finish` | CMA allocation latency histograms |
| `compaction.bpf` (`compaction.c`) | `tp_btf/mm_compaction_begin`, `tp_btf/mm_compaction_end` | Memory compaction latency histograms |
| `directReclaim.bpf` (`directReclaim.c`) | `tp_btf/mm_vmscan_direct_reclaim_begin`, `tp_btf/mm_vmscan_direct_reclaim_end` | Direct-reclaim latency histograms |
| `dmabufStats.bpf` (`dmabufStats.c`) | `kprobe/dma_buf_export` | Exported DMA-BUF size histograms |
| `kswapdLatency.bpf` (`kswapdLatency.c`) | `tp_btf/mm_vmscan_kswapd_wake`, `tp_btf/mm_vmscan_kswapd_sleep` | `kswapd` awake-duration histograms |

This pipeline stays off until `load_kernel_telemetry_bpf` is enabled. Because the histograms
aggregate in kernel BPF maps, userspace collectors can poll reclaim, compaction, and DMA-BUF
distributions without high-frequency ftrace overhead.

---

## 8.8 App Memory Management

### 8.8.1 ActivityManager Memory Trimming

The Android framework actively manages app memory through the `ActivityManagerService` (AMS).
When the system detects memory pressure, AMS sends `onTrimMemory()` callbacks to applications.
The callbacks give them the opportunity to release cached resources before the system resorts to killing
processes.

The trim levels are defined in `ComponentCallbacks2.java`:

```java
// frameworks/base/core/java/android/content/ComponentCallbacks2.java

// Running process levels (app is in foreground or near-foreground)
static final int TRIM_MEMORY_RUNNING_MODERATE = 5;   // Moderate pressure
static final int TRIM_MEMORY_RUNNING_LOW = 10;        // Low memory available
static final int TRIM_MEMORY_RUNNING_CRITICAL = 15;   // Critical, kills imminent

// Background process levels
static final int TRIM_MEMORY_UI_HIDDEN = 20;          // UI no longer visible
static final int TRIM_MEMORY_BACKGROUND = 40;          // In background LRU list
static final int TRIM_MEMORY_MODERATE = 60;            // Middle of LRU list
static final int TRIM_MEMORY_COMPLETE = 80;            // Bottom of LRU list
```

```mermaid
graph TD
    subgraph "Memory Trim Levels"
        direction TB
        A["TRIM_MEMORY_RUNNING_MODERATE (5)<br/>System is under moderate pressure"]
        B["TRIM_MEMORY_RUNNING_LOW (10)<br/>System is running low"]
        C["TRIM_MEMORY_RUNNING_CRITICAL (15)<br/>System about to kill processes"]
        D["TRIM_MEMORY_UI_HIDDEN (20)<br/>App UI no longer visible"]
        E["TRIM_MEMORY_BACKGROUND (40)<br/>App is in background list"]
        F["TRIM_MEMORY_MODERATE (60)<br/>App in middle of list"]
        G["TRIM_MEMORY_COMPLETE (80)<br/>App near end of list<br/>Kill imminent"]
    end

    A -->|"Increasing<br/>pressure"| B -->|"Increasing<br/>pressure"| C
    D -->|"App moves<br/>down LRU"| E -->|"App moves<br/>down LRU"| F -->|"App moves<br/>down LRU"| G

    style A fill:#88cc88
    style B fill:#cccc44
    style C fill:#cc8844
    style D fill:#cccccc
    style E fill:#cc8844
    style F fill:#cc4444
    style G fill:#aa2222,color:#fff
```

### 8.8.2 The AppProfiler

The `AppProfiler` class (`frameworks/base/services/core/java/com/android/server/am/AppProfiler.java`)
manages memory state tracking and trim callbacks:

```java
// frameworks/base/services/core/java/com/android/server/am/AppProfiler.java

public class AppProfiler {
    // Called periodically to update low memory state
    void updateLowMemStateLSP(int numCached, int numEmpty, long now) {
        // Determine current memory state
        // Send TRIM_MEMORY callbacks to appropriate processes
    }

    // Trim UI-hidden processes
    private void trimMemoryUiHiddenIfNecessaryLSP(ProcessRecord app) {
        // Send TRIM_MEMORY_UI_HIDDEN when app loses visibility
    }
}
```

### 8.8.3 ProcessList and OOM Adjustment

The `ProcessList` class manages the mapping between process importance and OOM scores:

```java
// frameworks/base/services/core/java/com/android/server/am/psc/Constants.java
// (OOM adjustment levels, lines ~77-162; ProcessList static-imports them)
public static final int CACHED_APP_MIN_ADJ = 900;
public static final int PERCEPTIBLE_APP_ADJ = 200;
public static final int VISIBLE_APP_ADJ = 100;
public static final int FOREGROUND_APP_ADJ = 0;

// frameworks/base/services/core/java/com/android/server/am/ProcessList.java
public final class ProcessList {
    // OOM levels reported to lmkd alongside the minfree thresholds
    private final int[] mOomAdj = new int[] {
        FOREGROUND_APP_ADJ, VISIBLE_APP_ADJ, PERCEPTIBLE_APP_ADJ,
        PERCEPTIBLE_LOW_APP_ADJ, CACHED_APP_MIN_ADJ,
        CACHED_APP_LMK_FIRST_ADJ
    };

    // Set the oom_adj for a process
    public static void setOomAdj(int pid, int uid, int amt) {
        // Writes to /proc/[pid]/oom_score_adj via lmkd socket
    }
}
```

### 8.8.4 How AMS Communicates with lmkd

The communication flow when a process priority changes:

```mermaid
sequenceDiagram
    participant App as Activity Lifecycle
    participant AMS as Activity Manager
    participant OomAdj as OomAdjuster
    participant ProcList as ProcessList
    participant LMKD as lmkd

    App->>AMS: Activity paused/stopped
    AMS->>OomAdj: updateOomAdjLocked()
    OomAdj->>OomAdj: Compute new oom_adj<br/>based on activity state
    OomAdj->>ProcList: setOomAdj(pid, uid, newAdj)
    ProcList->>LMKD: LMK_PROCPRIO packet<br/>(via Unix socket)
    LMKD->>LMKD: Update proc in adjslot_list
    LMKD->>LMKD: Write to /proc/pid/oom_score_adj
    LMKD->>LMKD: Set cgroup soft limit

    Note over App,LMKD: Process priority now reflects<br/>its current importance
```

### 8.8.5 Memory Limits and Thresholds

Android imposes several memory limits on applications:

```mermaid
graph TD
    subgraph "Per-App Memory Limits"
        DalvikLimit["dalvik.vm.heapsize<br/>(max Dalvik heap, e.g., 512 MB)"]
        GrowthLimit["dalvik.vm.heapgrowthlimit<br/>(default heap limit, e.g., 256 MB)"]
        LargeHeap["android:largeHeap=true<br/>(allows up to heapsize)"]
        NativeLimit["No hard limit<br/>(bounded by system RAM<br/>and lmkd kills)"]
    end

    GrowthLimit -->|"App requests<br/>largeHeap"| LargeHeap
    LargeHeap --> DalvikLimit

    subgraph "System-wide Thresholds"
        CachedThresh["Cached app threshold<br/>(typically ~250 MB free)"]
        VisibleThresh["Visible app threshold<br/>(typically ~100 MB free)"]
        ForegroundThresh["Foreground app threshold<br/>(typically ~75 MB free)"]
    end
```

The ProcessList computes minfree levels based on device RAM:

```java
// frameworks/base/services/core/java/com/android/server/am/ProcessList.java
// (minfree level computation, abbreviated)
// Scale minfree levels based on device memory size
final long cachedAppMem = getMemLevel(CACHED_APP_MIN_ADJ);
// visibleAppThreshold, foregroundAppThreshold, etc. are derived
// from the device's total RAM and reported to the kernel/lmkd
```

### 8.8.6 The Process Lifecycle and Memory

Understanding how process lifecycle states map to memory management:

```mermaid
stateDiagram-v2
    [*] --> Created: Process fork'd from Zygote
    Created --> Foreground: Activity started/resumed
    Foreground --> Visible: Activity partially obscured
    Visible --> Perceptible: Service with notification
    Perceptible --> Background: Activity stopped
    Background --> Cached: No active components
    Cached --> Killed: lmkd kills

    Foreground --> Background: onStop
    Background --> Foreground: onRestart
    Cached --> Foreground: onRestart
    Background --> Cached: All components stopped

    state Foreground {
        [*] --> Active: oom_adj = 0
        Active --> [*]: Still using memory
        note right of Active: Full memory access<br/>No trim callbacks
    }

    state Cached {
        [*] --> LowPriority: oom_adj = 900-999
        LowPriority --> [*]: Candidate for killing
        note right of LowPriority: onTrimMemory COMPLETE<br/>should release everything
    }

    state Killed {
        [*] --> Destroyed: Memory reclaimed
        note right of Destroyed: Process gone<br/>Saved state in Bundle
    }
```

### 8.8.7 Best Practices for App Developers

App developers should implement `onTrimMemory()` to release resources proactively:

```java
public class MyApplication extends Application {
    @Override
    public void onTrimMemory(int level) {
        super.onTrimMemory(level);

        if (level >= TRIM_MEMORY_COMPLETE) {
            // Release ALL cached data
            clearImageCache();
            clearDatabaseCache();
            releasePooledConnections();
        } else if (level >= TRIM_MEMORY_MODERATE) {
            // Release most cached data
            trimImageCacheToHalf();
            clearDatabaseCache();
        } else if (level >= TRIM_MEMORY_BACKGROUND) {
            // Release non-essential cached data
            trimImageCacheToQuarter();
        } else if (level >= TRIM_MEMORY_UI_HIDDEN) {
            // UI is hidden; release UI-specific resources
            releaseLayoutInflaterCache();
            clearBitmapCacheForInvisibleViews();
        }
    }
}
```

Key guidelines:

1. **Always respond to `TRIM_MEMORY_UI_HIDDEN`** -- this is the first signal that your app is no
   longer visible.
2. **Release caches progressively** -- do not release everything at `TRIM_MEMORY_BACKGROUND`; the
   app may return to the foreground.
3. **Avoid holding large bitmaps** -- use `Bitmap.recycle()` or let the GC handle it.
4. **Use `onLowMemory()`** as a fallback for pre-API-14 compatibility.
5. **Profile regularly** -- use `adb shell dumpsys meminfo <package>` to verify that your trim
   callbacks are effective.

### 8.8.8 ART Garbage Collection and Memory

The Android Runtime (ART) manages Java/Kotlin object memory through garbage collection. Key
memory spaces:

```mermaid
graph TD
    subgraph "ART Heap Spaces"
        Main["Main Space<br/>(RegionSpace or BumpPointer)<br/>Most allocations"]
        LOS["Large Object Space<br/>Objects > 12 KB"]
        ImageSpace["Image Space<br/>Boot image classes<br/>(.art files)"]
        NonMoving["Non-Moving Space<br/>JNI globals, interned strings"]
        ZygoteSpace["Zygote Space<br/>Shared with all apps<br/>(CoW after fork)"]
    end

    subgraph "GC Algorithms"
        CMC["Concurrent Mark-Compact (CMC)<br/>Default collector<br/>userfaultfd-based, compacting"]
        CC["Concurrent Copying (CC)<br/>Previous default<br/>Low pause, compacting"]
    end

    Main --> CMC
    LOS --> CMC
    NonMoving --> CMC
```

The default collector is selected at build time (`ART_DEFAULT_GC_TYPE`, default `CMC` in
`art/build/art.go`). CMC compacts the main space using the kernel's `userfaultfd` mechanism. It
mark-sweeps the non-moving and large object spaces in the same collection. Concurrent Copying
(CC) was the previous default and remains selectable.

ART triggers GC based on:

- **Heap growth**: When the heap exceeds its current target size.
- **Explicit request**: `System.gc()` or `Runtime.gc()`.
- **Native memory pressure**: Native allocations tracked via `mallinfo()`.
- **Background transition**: When the app goes to background, ART performs a compacting GC to
  reduce fragmentation and memory footprint.

On `processInBackground()`, `ActivityThread.GcIdler` also runs `purgePendingResources()`
to reclaim idle native Scudo heap pages (Section 8.9.4).

---

## 8.9 Kernel Memory Features

### 8.9.1 KASAN (Kernel Address Sanitizer)

KASAN detects out-of-bounds accesses and use-after-free bugs in kernel code. It is enabled in
Android debug/development builds:

```
CONFIG_KASAN=y
CONFIG_KASAN_GENERIC=y   # Software-based, slower but comprehensive
# or
CONFIG_KASAN_SW_TAGS=y   # ARM64 tag-based, faster
# or
CONFIG_KASAN_HW_TAGS=y   # Hardware MTE-based, minimal overhead
```

KASAN works by maintaining a shadow memory region that tracks the validity of each memory
byte. For every 8 bytes of real memory, KASAN uses 1 byte of shadow memory to record which
bytes are accessible:

```mermaid
graph TD
    subgraph "KASAN Shadow Memory"
        Real["Real Memory<br/>8 bytes"]
        Shadow["Shadow Byte<br/>1 byte"]
    end

    Real --> Shadow

    subgraph "Shadow Values"
        V0["0x00: All 8 bytes valid"]
        V1["0x01-0x07: First N bytes valid"]
        VN["0xFC: Slab object redzone"]
        VF["0xFB: Freed slab object"]
        VA["0xF1: Stack left redzone"]
        VB["0xF8: Inaccessible vmalloc area"]
    end
```

### 8.9.2 MTE (Memory Tagging Extension)

ARM's Memory Tagging Extension (MTE), available from ARMv8.5, provides hardware-assisted
memory safety. Android was the first major platform to adopt MTE system-wide.

MTE assigns a 4-bit tag (0-15) to both pointers and memory allocations. The pointer's tag rides
in bits 59:56. These bits are in the top byte that AArch64's Top-Byte-Ignore feature already
excludes from address translation. So the addressable virtual address is unchanged at 56 bits.
The hardware checks that the pointer tag matches the memory tag on every access:

```mermaid
graph LR
    subgraph "MTE-Tagged Pointer"
        Tag["Tag<br/>(4 bits, 59:56)"]
        Addr["Virtual Address<br/>(56 bits, 55:0)"]
    end

    subgraph "Physical Memory"
        MT1["Allocation 1<br/>Tag: 0x3"]
        MT2["Allocation 2<br/>Tag: 0x7"]
        MT3["Free memory<br/>Tag: 0xA"]
    end

    Tag -->|"Must match"| MT1

    style Tag fill:#ff9900,color:#000
    style MT1 fill:#ff9900,color:#000
```

Android's MTE configuration:

```
# Kernel config
CONFIG_ARM64_MTE=y
CONFIG_KASAN_HW_TAGS=y

# Per-process MTE mode (Android property)
arm64.memtag.process.<process_name>=sync   # Synchronous: crash on error
arm64.memtag.process.<process_name>=async  # Asynchronous: delayed reporting
arm64.memtag.process.<process_name>=off    # Disabled
```

MTE modes:

| Mode | Overhead | Detection | Use Case |
|---|---|---|---|
| Synchronous | ~3-5% | Immediate crash on violation | Testing, security-critical processes |
| Asymmetric | ~1-2% | Sync for reads, async for writes | Production on some devices |
| Asynchronous | <1% | Delayed reporting via SIGSEGV | Production monitoring |

### 8.9.3 GWP-ASan

GWP-ASan is a probabilistic memory error detector that instruments a small fraction of
allocations. Upstream expands it as the recursive acronym "GWP-ASan Will Provide Allocation
SANity". Unlike full ASan, it has negligible runtime overhead, so it can run on production
builds.

Since Android 14 ordinary apps get it by default too. System processes, system apps and
apps left at `Mode::APP_MANIFEST_DEFAULT` all enable GWP-ASan through 1-in-128 random process
sampling (`kDefaultProcessSampling` in `bionic/libc/bionic/gwp_asan_wrappers.cpp`). Setting
`android:gwpAsanMode="always"` drops the process sampling, so every process of the app is
guarded. The value `android:gwpAsanMode="never"` is the opt-out. It is the only mode that leaves
GWP-ASan off (`bionic/libc/platform/bionic/malloc.h`, the `Mode` enum).

Key features:

- **Guard pages**: Selected allocations are placed in their own page with guard pages before and
  after, catching overflows immediately.
- **Delayed free**: Freed memory is quarantined and its pages are marked inaccessible, catching
  use-after-free.
- **Probabilistic**: Only about 1 in 2500 allocations is guarded by default
  (`kDefaultSampleRate = 2500` in `bionic/libc/bionic/gwp_asan_wrappers.cpp`), keeping overhead
  near zero.
- **Crash reports**: When a bug is detected, the crash report includes the allocation and
  deallocation backtraces.

The `libmemunreachable` code recognizes GWP-ASan mappings:

```c++
// system/memory/libmemunreachable/MemUnreachable.cpp (line 258)
} else if (mapping_name == "[anon:libc_malloc]" ||
           android::base::StartsWith(mapping_name, "[anon:scudo:") ||
           android::base::StartsWith(mapping_name, "[anon:GWP-ASan")) {
    heap_mappings.emplace_back(*it);
}
```

Configuration via Android manifest:

```xml
<application android:gwpAsanMode="always">
    <!-- Guard every process of this app: no 1-in-128 process sampling -->
</application>
```

Or via the bionic system properties (`bionic/libc/bionic/gwp_asan_wrappers.cpp`):

```
# 1-in-N process sampling for system processes (default 128)
libc.debug.gwp_asan.process_sampling.system_default
# 1-in-N allocation sampling once enabled (default 2500)
libc.debug.gwp_asan.sample_rate.system_default
# Per-process override by executable basename
libc.debug.gwp_asan.sample_rate.<basename>
```

Matching `app_default` variants and `libc.debug.gwp_asan.max_allocs.*` properties control app
processes and the guarded-allocation pool size.

### 8.9.4 Scudo: Android's Hardened Allocator

Scudo is Android's default memory allocator (replacing jemalloc since Android 11). It is
designed to be both fast and resistant to heap exploitation:

Security features:

- **Chunk header checksums**: Each allocation has a checksum that detects corruption.
- **Quarantine**: Recently freed chunks are quarantined to catch use-after-free.
- **Guard pages**: Randomly inserted guard pages between allocation regions.
- **Randomization**: Allocation addresses are randomized to defeat heap spraying.

Performance features:

- **Per-thread caches**: Thread-local storage for fast allocation without locking.
- **Size-class based**: Fixed-size allocations for common sizes reduce fragmentation.
- **Primary and secondary allocators**: Small allocations use the primary (fast); large
  allocations use mmap directly.

```mermaid
graph TD
    subgraph "Scudo Allocator Architecture"
        App["Application malloc/free"]
        TCache["Per-Thread Cache<br/>(lock-free)"]
        Primary["Primary Allocator<br/>(size classes: 16B-64KB)<br/>Region-based"]
        Secondary["Secondary Allocator<br/>(>64KB)<br/>mmap-based"]
        Quarantine["Quarantine<br/>(delayed free)"]
    end

    App --> TCache
    TCache --> Primary
    TCache --> Secondary
    Primary --> Quarantine
    Secondary --> Quarantine

    subgraph "Security Checks"
        HC["Header Checksum"]
        AB["Alignment Check"]
        DC["Double-Free Detection"]
    end

    Primary --> HC
    Primary --> AB
    Quarantine --> DC
```

When an app becomes idle or moves to the background, `ActivityThread.purgePendingResources()`
invokes `nPurgePendingResources()`
(`frameworks/base/core/java/android/app/ActivityThread.java:1623-1626,3019-3037,9908-9912`).
Under `android.os.scudo_purge_all_enabled`
(`frameworks/base/core/java/android/os/flags.aconfig:447-452`, `ENABLED` and `READ_ONLY` in
`cp4a`), `android_app_ActivityThread_purgePendingResources()` switches from `mallopt(M_PURGE, 0)`
to `mallopt(M_PURGE_ALL, 0)` (`frameworks/base/core/jni/android_app_ActivityThread.cpp:29-36`).
Scudo then returns all reclaimable heap pages to the kernel instead of waiting for normal
decay (see Chapter 7, Section 7.7.3).

### 8.9.5 MTE Integration with the Android Memory Stack


MTE's integration with Android's memory subsystem is comprehensive:

```mermaid
graph TD
    subgraph "MTE Integration Points"
        Scudo_MTE["Scudo Allocator<br/>- Tags each allocation<br/>- Re-tags on free<br/>- Checks on malloc/free"]
        Stack_MTE["Stack Protection<br/>- Compiler tags stack frames<br/>- Detects stack buffer overflow<br/>- Tags change per function call"]
        Heap_MTE["Heap Protection<br/>- Use-after-free detection<br/>- Buffer overflow detection<br/>- Double-free detection"]
        Kernel_MTE["Kernel MTE (KASAN_HW_TAGS)<br/>- Kernel heap tagging<br/>- Slab allocator integration<br/>- Near-zero overhead"]
    end

    subgraph "Configuration"
        Manifest["AndroidManifest.xml<br/>android:memtagMode"]
        SysProp["System property<br/>arm64.memtag.process.*"]
        BuildConfig["Build config<br/>SANITIZE_TARGET=memtag_heap"]
        KernelConfig["Kernel config<br/>CONFIG_ARM64_MTE<br/>CONFIG_KASAN_HW_TAGS"]
    end

    Manifest --> Scudo_MTE
    SysProp --> Scudo_MTE
    BuildConfig --> Heap_MTE
    KernelConfig --> Kernel_MTE
```

Android's MTE deployment strategy:

1. **Phase 1** (Android 12): MTE available on supported hardware, opt-in per-app.
2. **Phase 2** (Android 13-14): System processes run with MTE by default on supported devices.
3. **Phase 3** (Android 15+): Expanding to more processes, async mode for production.

When MTE detects an error, the fault generates a `SIGSEGV` with `si_code = SEGV_MTEAERR`
(async) or `SEGV_MTESERR` (sync). The crash report includes:

- The faulting address with its tag.
- The expected tag (from the memory allocation).
- The allocation and (if available) deallocation backtraces.
- Whether this was a buffer overflow, use-after-free, or other violation.

### 8.9.6 Kernel Same-page Merging (KSM)


KSM scans memory for pages with identical content and merges them using copy-on-write. This is
particularly beneficial on Android where multiple instances of the same app or library may exist
in memory:

```
# Enable KSM (if compiled into kernel)
echo 1 > /sys/kernel/mm/ksm/run
echo 100 > /sys/kernel/mm/ksm/sleep_millisecs
echo 1000 > /sys/kernel/mm/ksm/pages_to_scan

# Monitor KSM effectiveness
cat /sys/kernel/mm/ksm/pages_sharing    # Pages being shared
cat /sys/kernel/mm/ksm/pages_shared     # Unique pages shared
cat /sys/kernel/mm/ksm/pages_unshared   # Pages scanned but unique
```

On Android, KSM is most effective for:

- Zygote-forked app processes that have not yet diverged.
- Multiple instances of the same WebView content.
- ART's compiled code cache when multiple apps use the same libraries.

### 8.9.7 Transparent Huge Pages (THP)

THP lets the kernel use 2 MB pages (on ARM64) instead of 4 KB pages. This reduces TLB misses
and improves performance for large contiguous allocations:

```
# Android kernel typically enables THP selectively
CONFIG_TRANSPARENT_HUGEPAGE=y
echo madvise > /sys/kernel/mm/transparent_hugepage/enabled
```

On Android, THP is usually set to `madvise` mode, meaning only memory regions explicitly marked
with `madvise(MADV_HUGEPAGE)` will use huge pages. This prevents unexpected memory bloat from
automatic huge page promotion.

---

## 8.10 mmd: The Memory Management Daemon

Before Android 17, ZRAM was set up by the `swapon_all` init builtin and maintained by ad-hoc
logic inside `system_server`. Knobs were scattered across the `config.xml` overlay
(`config_zramWriteback`) and `ro.zram.*` system properties. Android 17 consolidates all of this
into a single native Rust daemon, the Memory Management Daemon (`mmd`). Its stated goals are to
centralize ZRAM configuration and to separate swap management from `system_server`
(`system/memory/mmd/README.md`).

**Source directory**: `system/memory/mmd/` (Rust)

| File | Purpose |
|---|---|
| `README.md` | Design overview and the full `mmd.zram.*` property reference |
| `mmd.rc` | Init definitions for the `mmd` and `mmd_setup` services |
| `src/main.rs` | Daemon entry point; registers the `mmd` Binder service |
| `aidl/android/os/IMmd.aidl` | The `IMmd` Binder interface |
| `aidl/android/os/IMmdProcessWritebackCallback.aidl` | Per-process writeback completion callback |
| `src/service.rs` | `MmdService` Binder implementation and the work queue |
| `src/zram/setup.rs` | Per-boot ZRAM device configuration, `mkswap`, and `swapon` |
| `src/mmd_setup.rs` | `mmd_setup` entry point; DM-backed `zram_wb` or loop writeback setup |
| `src/zram/writeback.rs` | Idle writeback policy |
| `src/zram/recompression.rs` | Recompression policy |
| `src/zram/idle.rs` | Idle-page age tracking |
| `src/zram/per_process_ioctls.rs` | Rust wrappers for zRAM per-process ioctls |
| `src/atom.rs` | statsd atom producers for ZRAM telemetry |
| `flags.aconfig` | The `android.mmd.flags.mmd_enabled` feature flag |

### 8.10.1 Why a Dedicated Daemon

The README frames the motivation as two-fold. First, the old configuration story was fragmented.
The zRAM size, compression algorithm, and writeback were spread across an init builtin, an overlay
resource, and a family of read-only properties. This made per-device tuning awkward. It also made
it harder to add new features (such as recompression). Centralizing the logic in one daemon makes
the configuration surface uniform and gives a single place to implement policy.

Second, swap management is a separation-of-concerns problem. Keeping it inside `system_server`
couples a core, security-sensitive service to a steady stream of swap maintenance work. `mmd`
pulls that out into a small, dedicated process.

`mmd` is gated behind an AConfig flag (`android.mmd.flags.mmd_enabled`,
`system/memory/mmd/flags.aconfig`). Init's `on property` triggers cannot read AConfig flags
directly. So `mmd.rc` runs `mmd --set-property` at `sys.boot_completed=1` to copy the flag value
into the `mmd.enabled_aconfig` system property. The rest of the boot sequence keys off that
property.

### 8.10.2 The mmd and mmd_setup Services

`mmd.rc` defines two init services with distinct privilege levels:

#### Init service split between mmd and mmd_setup

```mermaid
graph TD
    BootComplete["sys.boot_completed=1"] --> SetProp["exec /system/bin/mmd --set-property<br/>(copies AConfig flag to<br/>mmd.enabled_aconfig)"]
    SetProp --> FlagCheck{"mmd.enabled_aconfig<br/>== true?"}
    FlagCheck -->|"no"| Idle["mmd stays disabled"]
    FlagCheck -->|"yes"| StartSetup["start mmd_setup<br/>(user root, oneshot)"]
    StartSetup --> Setup["Create zram devices,<br/>mkswap, swapon,<br/>attach zram_wb DM or loop dev"]
    Setup --> SetupDone["mmd.setup_complete=true"]
    SetupDone --> EnableMmd["enable mmd<br/>(user mmd, CAP_SYS_NICE)"]
    EnableMmd --> Service["mmd MmdService<br/>handles maintenance"]

    style Setup fill:#cc8844,color:#000
    style Service fill:#44cc44,color:#000
```

- **`mmd_setup`** runs as `root` and is a `oneshot` service. ZRAM activation needs write access to
  `/dev/loop-control` and a range of zram sysfs nodes. The one-time setup runs privileged and then
  exits, so the long-lived daemon does not need those permissions. It sizes the device from
  `mmd.zram.size` (a byte count, or a percentage of RAM, default `50%`), selects the compression
  algorithm, runs `mkswap`, and calls `swapon`.
- **`mmd`** runs as the unprivileged `mmd` user with only `CAP_SYS_NICE` (needed for per-process
  writeback). It starts only after `mmd.setup_complete=true` and handles ongoing maintenance.

In Android 17 QPR2, writeback backing storage gains a Device-Mapper path ahead of loopback files.
When `mmd.zram.writeback.partition_name` is set, `vold` (`setup_zram_writeback_dm_device()` in
`system/vold/MetadataCrypt.cpp:340-384`) precreates `/dev/block/mapper/zram_wb` using
`dm-default-key`. It generates an ephemeral key and inherits the `/data` fstab metadata-encryption
options. During boot, `mmd_setup` (`system/memory/mmd/src/mmd_setup.rs:70, 191-220`) attaches
`/dev/block/mapper/zram_wb` directly; if that device is missing or unreadable, it falls back to an
`O_TMPFILE` loop device under `/data/per_boot/zram` (`mmd_setup.rs:75`).

`mmd_setup` packs an optional swap priority into the `swapon` flags using `SWAP_FLAG_PREFER`
(`system/memory/mmd/src/zram/setup.rs`). Android 17 supports multiple zram devices through
`mmd.zram.num_devices`, with per-device property lists. The `mmd` daemon registers
its Binder service under the name `mmd` in `system/memory/mmd/src/main.rs`.

### 8.10.3 ZRAM Maintenance over Binder

With `mmd` owning ZRAM, periodic maintenance (idle writeback and recompression) is no longer
driven by `system_server`'s own timers. Instead, `system_server` schedules a `JobService`
(`frameworks/base/services/core/java/com/android/server/memory/ZramMaintenance.java`). The job
fires when enough time has elapsed, the device is idle, and the battery is not low. Then it sends
a one-way *hint* to `mmd`:

```java
// frameworks/base/services/core/java/com/android/server/memory/ZramMaintenance.java
IBinder binder = ServiceManager.getService("mmd");
IMmd mmd = IMmd.Stub.asInterface(binder);
// ...
if (checkStatus && !mmd.isZramMaintenanceSupported()) {
    // device does not use zram; nothing to do
}
mmd.doZramMaintenanceAsync();
```

The hint and command methods of `IMmd` (`doZramMaintenanceAsync`,
`asyncWritebackProcessZramMemory`, `asyncPrefetchProcessZramMemory`) are declared `oneway`.
`mmd` treats everything passed from outside as a *hint* and applies its own policy. So the
caller never blocks on them. The two capability queries (`isZramMaintenanceSupported`,
`supportsProcessMemoryZramOps`) are ordinary blocking Binder calls, which is why
`ZramMaintenance` invokes them from a background thread
(`system/memory/mmd/aidl/android/os/IMmd.aidl`).

When the maintenance hint arrives, `mmd` decides
whether to write back idle pages, recompress pages with a stronger algorithm (default `zstd`), or
do nothing. It bases this on the `mmd.zram.writeback.*` and `mmd.zram.recompression.*` policy
properties and the device's recent memory utilization. Idle-page age is computed dynamically between a
minimum and maximum bound rather than using a single fixed threshold
(`system/memory/mmd/src/zram/idle.rs`).

Android 17 QPR2 updates two writeback defaults and controls:

- **Higher daily writeback cap**: `system/memory/mmd/src/zram/writeback.rs:182` raises the default
  `max_bytes_per_day` limit from 1 GiB to 24 GiB (`24 << 30`). This keeps writeback active on
  high-RAM devices while staying below UFS endurance thresholds.
- **Suspend duration as idle age**: `mmd.zram.idle_page.suspend_is_idle`
  (`system/memory/mmd/src/properties.rs:136`, default `false`) lets devices count suspend time
  toward idle-page age. When `false`, `mmd` tracks `SuspendHistory` (`src/main.rs:191`) and adds
  suspend duration to the target age (`writeback.rs:454-460`) so suspended time does not age pages.

A subtle correctness point: idle-page tracking depends on a kernel feature
(`CONFIG_ZRAM_TRACK_ENTRY_ACTIME` or `CONFIG_ZRAM_MEMORY_TRACKING`). When the kernel lacks it,
`mmd` falls back to a simpler behavior. It marks *all* zram pages idle when it starts. Then it
skips subsequent rounds until the required idle duration has elapsed
(`system/memory/mmd/README.md`, "Zram idle pages tracking").

### 8.10.4 Per-Process Writeback and Prefetch

The genuinely new low-memory capability in Android 17 is *per-process* ZRAM operations. Whole-device
idle writeback moves whatever happens to be cold. Per-process writeback lets the framework target
one process's compressed pages. This is useful when a specific cached app is unlikely to be
resumed soon. The `IMmd` interface gains three methods for this
(`system/memory/mmd/aidl/android/os/IMmd.aidl`):

```aidl
// system/memory/mmd/aidl/android/os/IMmd.aidl
boolean supportsProcessMemoryZramOps();
oneway void asyncWritebackProcessZramMemory(in ParcelFileDescriptor pidfd,
                                            in IMmdProcessWritebackCallback cb);
oneway void asyncPrefetchProcessZramMemory(in ParcelFileDescriptor pidfd);
```

- **`asyncWritebackProcessZramMemory(pidfd, cb)`** pushes the target process's zRAM-resident pages
  to the writeback backing device and reports a `WritebackStatus` plus bytes written through
  `IMmdProcessWritebackCallback.onProcessMemoryWritebackComplete()`. The status enum distinguishes
  `SUCCESS`, `FAILURE_DEVICE_FULL`, `FAILURE_UNSUPPORTED`, and `FAILURE_OTHER`
  (`system/memory/mmd/aidl/android/os/IMmdProcessWritebackCallback.aidl`).
- **`asyncPrefetchProcessZramMemory(pidfd)`** is the inverse. It pulls a process's written-back
  pages back into the compressed pool. It is meant to run just before a cached app is resumed, so
  the resume does not stall on backing-device reads.

Processes are identified by `pidfd` rather than raw PID, which closes the PID-reuse race the same
way lmkd's reaper does. Under the hood these ride new zRAM kernel ioctls
(`ZRAM_ANDROID_IOC_PROCESS_WRITEBACK_CMD` and `..._PREFETCH_CMD`, magic `0xBB`), wrapped in
`system/memory/mmd/src/zram/per_process_ioctls.rs`.

The caller is `CachedAppOptimizer`
(`frameworks/base/services/core/java/com/android/server/am/CachedAppOptimizer.java`), the same
ActivityManager component that owns the app freezer. It calls `supportsProcessMemoryZramOps()`
once to learn whether the device supports the feature. Then it issues
`asyncWritebackProcessZramMemory()` for processes it has frozen. This mirrors the freeze decision
into the swap subsystem.

mmd per-process ZRAM writeback and prefetch flow

```mermaid
sequenceDiagram
    participant CAO as CachedAppOptimizer (AMS)
    participant MMD as mmd MmdService
    participant Queue as Two-level work queue
    participant ZRAM as zram device + backing dev

    CAO->>MMD: asyncWritebackProcessZramMemory(pidfd, cb)
    MMD->>Queue: enqueue Writeback on other_work (low priority)
    Note over CAO,MMD: Later, app about to resume
    CAO->>MMD: asyncPrefetchProcessZramMemory(pidfd)
    MMD->>Queue: enqueue on prefetch_work (high priority)<br/>cancel pending writeback for same pidfd
    Queue->>ZRAM: PROCESS_PREFETCH ioctl
    ZRAM-->>MMD: pages pulled back into compressed pool
    MMD->>CAO: onProcessMemoryWritebackComplete (if cancelled: SUCCESS)
```

Internally `MmdService` runs a two-level work queue (`system/memory/mmd/src/service.rs`):
prefetch requests go on a high-priority `prefetch_work` deque. Writeback and periodic
maintenance go on a low-priority `other_work` deque. Crucially, a new prefetch for a process
cancels any still-pending writeback for that same process (matched via `pidfds_likely_equals`).
So a resume can never race a writeback that is about to evict the very pages that the prefetch
pulls back.

### 8.10.5 mmd as a statsd Producer

`mmd` reports its own ZRAM telemetry to statsd via `statslog_rust`
(`system/memory/mmd/src/atom.rs`): `ZramSetupExecuted` from the setup service, plus
`ZramMaintenanceExecuted`, `ZramMmStatMmd`, `ZramIoStatMmd`, and `ZramBdStatMmd` from maintenance.
This means the same compression-ratio, writeback, and I/O statistics that `lmkd` reads from
`/sys/block/zram0/` are also available as structured metrics. So a device fleet's swap behavior can
be analyzed off-device alongside lmkd kill atoms.

### 8.10.6 Relationship to lmkd and pmgd

`mmd` does not make kill decisions. It owns the *shape* of swap: how large zRAM is, what
compresses it, and which pages get written back or recompressed. `lmkd` (Section 8.2) remains the
component that decides *which process dies* under global pressure. It continues to read raw
zRAM statistics from sysfs when it computes easily-available memory (Section 8.4.4). The two are
complementary: `mmd` widens the effective memory budget by managing compressed swap well, and
`lmkd` enforces the budget when it is exhausted.

A third daemon, the Process Memory Guardian (`pmgd`, `system/memory/guardian/`), sits between
them conceptually. Where `lmkd` and `mmd` reason about *system-wide* memory, `pmgd` watches
*individual* named processes. It uses `inotify` on a cgroup-v2 `memory.events` file to detect when
a monitored process crosses its `memory.high` threshold. Then it waits a configurable reclaim grace
period. It kills the process if the process stays over its limit or exceeds a hard
`anon_limit_in_mb`. Before the kill, it emits a statsd memory atom.

Its target list and limits are vendor-supplied via `/vendor/etc/pmgd/config.json`. It rate-limits
itself to one kill per target per reboot, using `/data/misc/pmgd/history.json` to avoid boot
loops. In Android 17 QPR2, `pmgd` adds support for vendor targets with application UIDs
(`uid >= 10000`, `FIRST_APPLICATION_UID` in `system/memory/guardian/src/utils.rs:53`) by watching
`/sys/fs/cgroup/apps` (`src/watcher.rs:46`, `src/memcg_proc_memory_util.rs:42`). Vendors omit `uid`
in `config.json` so `pmgd` resolves dynamic app UIDs at runtime while logging a warning.

Android 17 QPR2 also removes the legacy `process_kill_enabled` and
`memory_guardian_uses_vendor_config` flags from `pmgd`. Two flags remain in
`system/memory/guardian/flags.aconfig`: `memory_guardian_enabled` (lines 4-9) and
`heap_dump_enabled` (lines 12-17, allowing `pmgd` to capture heap dumps). They pair with the
runtime kill switch
`persist.device_config.memory_management_native_boot.memory_guardian_kill_switch`
(`system/memory/guardian/src/main.rs:79`). `pmgd` is primarily a process-lifecycle and stability
mechanism rather than a swap mechanism. So this book documents it in Chapter 29 (Section 29.14),
and the key reference is `system/memory/guardian/README.md`.

## 8.11 The 4 KB to 16 KB Page-Size Transition

Android has historically used a 4 KB hardware page size on ARM64. Android 17 pushes the platform
toward a 16 KB page size. This trades a little memory overhead for measurable performance gains.
Larger pages mean fewer entries to map the same amount of memory. So the TLB covers more of the
working set, and the kernel walks shorter page tables.

This section covers the memory-subsystem consequences. Chapter 7 covers how the bionic dynamic
linker loads ELF segments under a larger page size. Chapter 18 covers the ART side.

### 8.11.1 What "Page Size" Touches

The page size is the granularity of nearly every memory operation, so changing it ripples widely:

```mermaid
graph TD
    PageSize["System page size<br/>(4 KB or 16 KB)"]

    PageSize --> Mmap["mmap alignment<br/>(offsets, lengths<br/>round to page size)"]
    PageSize --> ELF["ELF segment loading<br/>(p_align must allow<br/>system page size)"]
    PageSize --> Reclaim["Reclaim/swap unit<br/>(pages compressed,<br/>evicted, swapped whole)"]
    PageSize --> Metrics["Memory accounting<br/>(RSS/PSS counted<br/>in page multiples)"]
    PageSize --> Guard["Guard pages and<br/>allocator size classes"]

    style PageSize fill:#4488cc,color:#fff
```

Userspace code that hardcodes `4096` instead of querying `getpagesize()` / `sysconf(_SC_PAGESIZE)`
breaks on a 16 KB kernel. The `mmap` offsets and lengths must be multiples of the *runtime* page
size. Also, `mprotect` on a sub-page range silently rounds. The platform's own libraries are audited
for this; the linker, for instance, derives its alignment from `kPageSize` rather than a literal
(see Chapter 7).

### 8.11.2 Effects on the Memory Subsystem

A larger page size changes several mechanisms described earlier in this chapter:

| Mechanism | Effect of 16 KB pages |
|---|---|
| Demand paging | Each minor/major fault brings in 16 KB instead of 4 KB, reducing fault counts but increasing per-fault memory committed |
| zRAM / swap | The swap unit grows; a single compressed slot now holds a 16 KB page, changing zsmalloc size-class behavior and the orig/compr accounting `lmkd` reads |
| RSS/PSS accounting | All `/proc/[pid]/smaps`, `statm`, and `dumpsys meminfo` figures are counted in larger page multiples, so the smallest reportable footprint per mapping rises |
| Page cache | File-backed pages are cached and evicted in 16 KB units, which can read more data per fault but waste more on small files |
| lmkd watermarks | The kernel's zone watermarks and `totalreserve_pages` (Section 8.1.4) are expressed in pages; `lmkd`'s math is page-count based and already scales, but the byte values per page change |

`lmkd`, `libmeminfo`, and `mmd` all reason in *page counts* read from the kernel. They do not
assume a fixed byte-per-page constant. So they continue to work on a 16 KB kernel without
arithmetic changes. The visible difference is in absolute byte figures: the same number of pages
now represents four times the bytes.

### 8.11.3 Compatibility and Rollout

A 16 KB kernel can only run apps and native libraries whose ELF segments are aligned to permit a
16 KB load. To smooth the migration:

- **Build alignment**: native libraries are built with a maximum page-size alignment so a single
  binary loads correctly on both 4 KB and 16 KB kernels.
- **Linker segment extension and padding**: the bionic linker extends or pads segments to satisfy
  the larger alignment at load time. A per-app compatibility property lets legacy code opt out.
  Chapter 7 covers the linker's segment extension and padding in `linker_phdr.cpp` --
  `kPageSize`, `FixMinAlignFor16KiB()` -- and the page-size compatibility property in detail.
- **Emulator and dev devices**: Android 17 ships 16 KB system images and emulator targets.
  Developers can test with them before they ship hardware that boots a 16 KB kernel by default.

The page size is observable at runtime:

```shell
# Query the running kernel's page size
adb shell getconf PAGE_SIZE
# 4096 on a 4 KB kernel, 16384 on a 16 KB kernel
```

For app developers the practical rule is simple: never assume 4096. Query the page size at
runtime and align `mmap`/`mprotect` arguments to it. Build native code with the toolchain's
16 KB alignment defaults, so the resulting `.so` files load on either kernel.

Android 17 QPR2 extracts `android::meminfo::kernel_page_size()` into a standalone C++ static
library, `libmeminfo_page_size` (`system/memory/libmeminfo/Android.bp:76-83`,
`include/meminfo/kernel_page_size.h:29`, `sdk_version: "current"`). C++ callers including `vold`
(`system/vold/fs/F2fs.cpp`), bionic tests, and CTS UffdGc tests read the real kernel page size from
`/proc/self/smaps`. This matters on x86_64 guests that emulate 16 KB userspace pages over a 4 KB
kernel.

Android 17 adds `amemdiff` (`system/memory/amemdiff/`), a host-side Python tool that measures the
memory impact of a 4 KB versus 16 KB page-size configuration. It quantifies the trade-off instead
of leaving it abstract. It connects to two devices over ADB (one booted 4 KB, one 16 KB). It
applies a fixed set of device configs to suppress variance. It drives a workload such as the
default `SteadyStateWorkload`. Then it probes each device repeatedly with `/proc/meminfo` and
`showmap`.

In Android 17 QPR2, `amemdiff` adds a slab-memory probe (`SystemProbeSlab` in
`system/memory/amemdiff/runnables/run_system_probe/system_probe_slab.py:28-228`) that parses
`/proc/slabinfo` into a `proc_slabinfo` table. It also executes multi-device data collection in
parallel with `ThreadPoolExecutor` (`system/memory/amemdiff/amemdiff.py:279-281`), guarding
database writes with a shared `db_lock` (`system/memory/amemdiff/run_config.py:52`).

It then emits per-device CSVs along with mean and mean-diff files. A developer can read from them
how much extra RAM the larger page size costs for the same workload, and where the fragmentation
lands. Building it with `m amemdiff` produces a host binary
(`out/host/linux-x86/bin/amemdiff`); its design is documented in `system/memory/amemdiff/README.md`.
It is a measurement harness rather than an on-device daemon. So it complements the page-count
reasoning above with concrete numbers for the validation of a device's move to 16 KB pages.

---

## 8.12 Memory Limiter and Memory Budgets

Android 17 adds a `system_server` service, `MemoryLimiter`, that caps app memory through cgroup v2
(`frameworks/base/services/core/java/com/android/server/am/MemoryLimiter.java`). In Android 17
QPR2, `MemoryLimiter` expands from a per-process prototype into a full cgroup and memory-budget
enforcer in `ActivityManagerService` (AMS). It supports UID-level limits, layered limit stacks,
manifest memory budgets, `WindowMetrics`-driven recalculation, `pmgd` exemption, and explicit
`ApplicationExitInfo` kill reasons.

It remains distinct from the native daemons in Section 8.10. `mmd` shapes swap, `lmkd` kills
processes under global pressure, and `pmgd` (Section 29.14) watches a vendor-named target list.
`MemoryLimiter` instead applies state-derived ceilings and budgets across application UIDs and
processes. `ActivityManagerService` constructs it with `MemoryLimiter.getDefaultMemoryLimiter()`
and calls `onSystemReady()` once the system is up.

### 8.12.1 Java Service, Native Worker, and Cgroup Events

`MemoryLimiter` splits across two layers. The Java class in the `am` package tracks process and
UID state, evaluates configuration and budgets, and drives a native worker over JNI
(`frameworks/base/services/core/jni/com_android_server_am_MemoryLimiter.cpp`). The native layer
writes limits into cgroup v2 files and monitors limit breaches with `inotify` (`IN_MODIFY`).

In Android 17 QPR2, the native worker watches `memory.events.local` instead of `memory.events`
(`com_android_server_am_MemoryLimiter.cpp:682, 1414`). It resolves `mCgroupRoot` from the
`MemEvents` task profile attribute (`com_android_server_am_MemoryLimiter.cpp:353, 357`) and
appends `memory.events.local` directly. Watching `memory.events.local` reports breaches strictly
at the watched UID or process cgroup without double-counting child events.

The two cgroup v2 attributes it programs are `memory.high` and `memory.swap.max`. `memory.high` is
a soft limit that throttles the target and triggers kernel reclaim when crossed. `memory.swap.max`
unconditionally caps swap for process targets, while UID targets set it to `LIMIT_IS_IGNORED`
(`MemoryLimiter.java:1441-1446`). Only `mMemWatcher` watches `memory.events.local`
(`MonitoredLimit::kMemoryHigh`); `kSwapMax` has no watch (`unwatch` is a no-op, and
`getEventCount(kSwapMax)` returns `0`, `com_android_server_am_MemoryLimiter.cpp:390-419, 453-489, 649`).
When `memory.events.local` fires, `handle_modify` sets `mMemWatcher.mTriggered = true`, adds
`mMemHighMargin` (`100 MB`) to `memory.high`, and switches to `RED_POLL_PERIOD_MS` (30 seconds)
polling (`com_android_server_am_MemoryLimiter.cpp:534-546, 596-604, 1288-1310`). Polling continues
until `anon + shmem + swap` drops below `mMemoryHighLimit - mMemHighHysteresis` (`10 MB` hysteresis,
`com_android_server_am_MemoryLimiter.cpp:610-623`).

### 8.12.2 UID-Level Limits, Limit Stacks, and Over-Limit Actions

`MemoryLimiter` monitors application UIDs (`uid >= FIRST_APPLICATION_UID`, i.e. 10000); system
UIDs remain exempt by default. To prevent duplicate enforcement, `MemoryLimiter` reads `pmgd`'s
target list through `PmgdConfigReader` (`MemoryLimiter.java:1563-1566`) and exempts every
`pmgd`-managed process from `MemoryLimiter` control.

In Android 17 QPR2, two flags extend `MemoryLimiter` beyond flat per-process limits:

- **UID-level cgroup limiting (`com.android.server.am.memory_limiter_uid`)**: Adds package-wide
  UID limiters driven by a `UidObserver` (`MemoryLimiter.java:841-843, 906-918`) alongside
  per-process limiters.
- **Layered limit stack (`com.android.server.am.memory_limiter_limit_stack`)**: Each
  `LimiterEnabled` instance maintains four ordered layers unconditionally once `ControllerEnabled`
  is active (`MemoryLimiter.java:1959-1985`). From lowest to highest precedence, these are system
  baseline (`mBaseline`), manifest budgets (`mManifest`), dynamic runtime budgets (`mDynamic`),
  and manual shell overrides (`mOverride`). `isMemoryLimiterSupported()` (`MemoryLimiter.java:2640`)
  checks `com.android.server.am.memory_limiter_limit_stack` to enable `MemoryLimiter` even without
  `/system/etc/memory-limiter-config.xml`.

System baseline limits map each `ActivityManager.ProcessState` to one of four limit classes:

| Limit class | `memory.high` | `memory.swap.max` |
|---|---|---|
| Unrestricted (`PERSISTENT`, `PERSISTENT_UI`) | unlimited | unlimited |
| Visible (`TOP`, `BOUND_TOP`, `IMPORTANT_FOREGROUND`, `TOP_SLEEPING`) | config `memVisible` | config `swapVisible` |
| Not-visible (foreground service, `SERVICE`, `RECEIVER`, `HOME`, `BACKUP`, etc.) | config `memNotVisible` | config `swapNotVisible` |
| Cached (`CACHED_*`) | unlimited (`"max"`) | unlimited (`"max"`) |

When a process or UID exceeds `memory.high`, the native layer notifies Java, which emits a statsd
atom and a log entry. Swap events are not watched and do not trigger notifications. During red-zone
polling, if combined `anon + shmem + swap` exceeds `memory.high` plus `memory.swap.max`,
`MemoryLimiter` runs a stronger action. It emits an `anon+swap` statsd atom, triggers
`ProfilingManager` diagnostics, and schedules a kill after `KILL_DELAY_MS` (30 seconds).
`killProcess()` (`MemoryLimiter.java:888-896`) records `ApplicationExitInfo.REASON_MEMORY_LIMITER`
when `android.app.memory_limiter_app_exitinfo` is enabled (otherwise `REASON_OTHER`), with
subreason `SUBREASON_KILL_UID` or `SUBREASON_KILL_PID`.

### 8.12.3 Manifest Memory Budgets, Configuration, and Flags

Behind `com.android.server.am.memory_limiter_sets_memory_budget`, `MemoryLimiter` enforces
app-declared budgets parsed into `ManifestMemoryBudgets`
(`frameworks/base/services/core/java/com/android/server/am/ManifestMemoryBudgets.java`). Manifest
budgets are always capped at the system ceiling by `budgetLimit()` (`MemoryLimiter.java:2136-2149`)
via `Limits.asBudget()` (`MemoryLimiter.java:474-478`). For budgets that declare display-scaling
terms, `MemoryLimiter` passes `WindowMetrics` and registers a `WindowMetricsListener`
(`MemoryLimiter.java:997-1055, 1227-1254, 2356`) to recalculate active budgets whenever display
geometry or density changes.

Behind `android.app.memory_budgets_enabled`
(`frameworks/base/core/java/android/app/performance.aconfig:80`), the framework moves
`getMemoryBudgets(ApplicationInfo)` from `ApplicationInfo` to `PackageManager`
(`frameworks/base/core/java/android/content/pm/PackageManager.java:6245`).
`ApplicationPackageManager.getMemoryBudgets()` (`ApplicationPackageManager.java:551-567`) caches
the returned `List<MemoryBudgetInfo>` on `ApplicationInfo.memoryBudgets` to avoid repeated Binder
calls.

System-wide baseline limits come from an optional XML file,
`/system/etc/memory-limiter-config.xml` (`MemoryLimiter.java:288`; Android 17 QPR2 removed the
vendor-override fallback). It is validated against
`frameworks/base/services/core/xsd/memory-limiter-config/memory-limiter-config.xsd` (schema
version 2.0). If the file is present but invalid, `getConfiguration()` throws a fatal
`IllegalArgumentException` (`MemoryLimiter.java:2546-2575`). When `memory_limiter_limit_stack` is
enabled (`ENABLED` `READ_ONLY` in `cp4a`), `isMemoryLimiterSupported()` returns `true` even without
the file (`MemoryLimiter.java:2639-2643`). `ControllerEnabled` then sets `mUserAppLimits` to
`ProcessLimits.sDisabled` (`MemoryLimiter.java:1535-1540`), disabling baseline ceilings while
keeping manifest, dynamic, and override layers active. Only when `memory_limiter_limit_stack` is
off does a missing file disable `MemoryLimiter` completely (`MemoryLimiter.java:2645-2648`).

Each `<limitSet>` carries `<minimumRequiredMemTotal>` (inclusive floor), an optional
`<maximumAllowedMemTotal>` (exclusive ceiling), and four MiB limits (`memVisible`, `memNotVisible`,
`swapVisible`, `swapNotVisible`). `MemoryLimiter` enforces `<maximumAllowedMemTotal>`
unconditionally whenever present in XML (`MemoryLimiter.java:2516-2521`), with no flag check. At
startup, `MemoryLimiter` selects the entry matching the device's total RAM. If none matches, it
disables baseline limits (or disables `MemoryLimiter` when `memory_limiter_limit_stack` is off)
without error.

The feature is controlled by aconfig flags in the `system_performance` namespace:

| Flag file | Package | Key flags |
|---|---|---|
| `frameworks/base/services/core/java/com/android/server/am/performance_flags.aconfig` | `com.android.server.am` | `memory_limiter_uid`, `memory_limiter_limit_stack`, `memory_limiter_sets_memory_budget` (`ENABLED` `READ_ONLY` in `cp4a`), `memory_limiter_swap` (enabled read-only since `cp2a`, no runtime check), `memory_limiter_trim_signals` (declared at line 57, not yet referenced) |
| `frameworks/base/core/java/android/app/performance.aconfig` | `android.app` | `memory_budgets_enabled`, `memory_limiter_app_exitinfo` (`ENABLED` `READ_ONLY` in `cp4a`), `memory_limiter_ram_tiers` (declared at line 113, not yet referenced) |

In `cp4a`, `memory_limiter_uid`, `memory_limiter_limit_stack`, `memory_limiter_sets_memory_budget`,
`memory_budgets_enabled`, and `memory_limiter_app_exitinfo` are all `ENABLED` and `READ_ONLY`. By
contrast, `memory_limiter_trim_signals` and `memory_limiter_ram_tiers` remain unreferenced, while
`load_kernel_telemetry_bpf` (Section 8.7.12) and `heap_dump_enabled` (Section 8.10.6) are
enabled only in `trunk_staging`.

### 8.12.4 Runtime Inspection

`am memory-limiter` (handled by `ActivityManagerShellCommand.runMemoryLimiter`) exposes the service
at runtime (`frameworks/base/services/core/java/com/android/server/am/MemoryLimiter.md:212-306`):

- **`am memory-limiter status`**: Prints monitoring state, active visible and not-visible memory
  and swap limits, watched counts, and breach event counts.
- **`am memory-limiter ignore <uid|all|none>`**: Temporarily excludes one UID or every process
  from limiting during benchmarking.
- **`am memory-limiter manual [-p <pid> | -u <uid>] <bytes|MB|GB|none>`**: Applies or clears a
  sticky absolute override on a process or UID; values above the active base limit fail with
  `InvalidLimitsException`.

### 8.12.5 Native Memory Budget Manager (NDK)

Android 17 QPR2 introduces preview native NDK APIs in
`frameworks/native/include/android/memory_budget_manager.h`, annotated `__INTRODUCED_IN(38)` and
exported in `frameworks/base/native/android/libandroid.map.txt:340-353` (`# introduced=38`).
Neither the NDK layer (`frameworks/base/native/android/Android.bp`, `memory_budget_manager.cpp`,
`lib.rs`) nor `MemoryBudgetService` checks `android.app.memory_budgets_enabled`. That flag is
`ENABLED` (`READ_ONLY`) in `cp4a`
(`build/release/aconfig/cp4a/android.app/memory_budgets_enabled_flag_values.textproto`) and gates
the Java and manifest surface (`PackageManager.getMemoryBudgets()`, `MemoryBudgetInfo`,
`ParsingPackageUtils`, and `ParsedProcessUtils`). Instead, the native NDK APIs are gated purely by
`__INTRODUCED_IN(38)` in the header and `libandroid.map.txt`, keeping them preview-only in Android
17 QPR2 (SDK 37.2).

The C entry points in `frameworks/base/native/android/memory_budget_manager.cpp` bridge to a Rust
implementation in `frameworks/base/native/android/rust/src/lib.rs:308-1044` and cover three groups:

- **Direct cgroup v2 usage and events**: `AMemoryBudgetManager_getPackageCurrentUsageBytes()`,
  `AMemoryBudgetManager_getProcessCurrentUsageBytes()`,
  `AMemoryBudgetManager_getPackageMemoryEventsFd()`, and
  `AMemoryBudgetManager_getProcessMemoryEventsFd()` (`memory_budget_manager.h:39, 49, 85, 120`).
  Package scope opens `memory.events` (`MemEvents`, `lib.rs:513`), while process scope opens
  `memory.events.local` (`MemEventsLocal`, `lib.rs:540`). Apps can read cgroup files directly
  because `libprocessgroup` chowns `memory.current`, `memory.events`, and `memory.stat` to the app
  UID (`system/core/libprocessgroup/processgroup.cpp:61-63, 491-496`).
- **Debounced `ALooper` event watcher**: `AMemoryBudgetWatcher_create()`,
  `AMemoryBudgetWatcher_destroy()`, and `AMemoryBudgetEvent_parseEvents()`
  (`memory_budget_manager.h:227-268`) debounce rapid pressure wakeups. They parse `memory.events` or
  `memory.events.local` into `AMemoryBudgetEvent` (`low`, `high`, `max`, `oom`, `oom_kill`,
  `oom_group_kill`).
- **Dynamic budget control**: `AMemoryBudgetManager_setPackageBudgetBytes()`,
  `setProcessBudgetBytes()`, `clearPackageBudget()`, and `clearProcessBudget()`
  (`memory_budget_manager.h:325-342, 387-399`) call the `"memory_budget"` Binder service. AMS
  registers `MemoryBudgetService`
  (`frameworks/base/services/core/java/com/android/server/am/MemoryBudgetService.java:34-115`) at
  `ActivityManagerService.java:2268`. That service delegates to `MemoryLimiter` and rejects
  package-scoped calls from isolated UIDs with `AMEMORY_BUDGET_RESULT_ERROR_PERMISSION_DENIED`. By
  contrast, `getPackageBudgetBytes()` and `getProcessBudgetBytes()`
  (`memory_budget_manager.h:357-375`) read cgroup v2 `memory.high` (`MemHigh`) directly without
  Binder IPC (`lib.rs:365-445`). For package scope, `getPackageBudgetBytes()` checks
  `is_isolated_process()` locally (`lib.rs:394`) and returns the same permission error for isolated
  callers.

#### MemoryLimiter and AMemoryBudgetManager architecture

```mermaid
flowchart TD
    App["App (Manifest + NDK AMemoryBudgetManager)"] -->|"getUsage / getBudget / events fd"| CGV2["cgroup v2<br/>memory.current, memory.high,<br/>memory.events / memory.events.local"]
    App -->|"set/clear budget IPC"| MBS["MemoryBudgetService<br/>('memory_budget' Binder)"]
    MBS --> ML["MemoryLimiter (AMS)<br/>baseline / manifest / dynamic / override"]
    WM["WindowMetricsListener<br/>+ PackageManager.getMemoryBudgets()"] --> ML
    PMGD["PmgdConfigReader<br/>(exempt list)"] --> ML
    ML -->|"JNI writes memory.high,<br/>memory.swap.max"| JNI["Native Worker<br/>(inotify on memory.events.local)"]
    JNI --> CGV2
    JNI -->|"breach callback"| ML
    ML -->|"30s kill"| AEI["ApplicationExitInfo<br/>(REASON_MEMORY_LIMITER)"]
```

---

## 8.13 Key Source Files Reference

| Component | Path |
|---|---|
| lmkd main implementation | `system/memory/lmkd/lmkd.cpp` |
| lmkd init service | `system/memory/lmkd/lmkd.rc` |
| mmd daemon entry / Binder registration | `system/memory/mmd/src/main.rs` |
| mmd Binder interface | `system/memory/mmd/aidl/android/os/IMmd.aidl` |
| mmd per-process writeback callback | `system/memory/mmd/aidl/android/os/IMmdProcessWritebackCallback.aidl` |
| mmd service / work queue | `system/memory/mmd/src/service.rs` |
| mmd zRAM setup | `system/memory/mmd/src/zram/setup.rs`, `system/memory/mmd/src/mmd_setup.rs` |
| vold DM zRAM writeback setup | `system/vold/MetadataCrypt.cpp` (`setup_zram_writeback_dm_device`) |
| mmd per-process zRAM ioctls | `system/memory/mmd/src/zram/per_process_ioctls.rs` |
| mmd init services | `system/memory/mmd/mmd.rc` |
| mmd design + property reference | `system/memory/mmd/README.md` |
| ZramMaintenance JobService | `frameworks/base/services/core/java/com/android/server/memory/ZramMaintenance.java` |
| CachedAppOptimizer (per-process writeback caller) | `frameworks/base/services/core/java/com/android/server/am/CachedAppOptimizer.java` |
| ActivityThread purge JNI hook | `frameworks/base/core/jni/android_app_ActivityThread.cpp` |
| Process Memory Guardian (pmgd) | `system/memory/guardian/README.md` (covered in Chapter 29) |
| Memory Limiter service (Java) | `frameworks/base/services/core/java/com/android/server/am/MemoryLimiter.java` |
| Memory Limiter manifest budgets | `frameworks/base/services/core/java/com/android/server/am/ManifestMemoryBudgets.java` |
| Memory Budget Binder service | `frameworks/base/services/core/java/com/android/server/am/MemoryBudgetService.java` |
| Native AMemoryBudgetManager NDK | `frameworks/native/include/android/memory_budget_manager.h`, `frameworks/base/native/android/memory_budget_manager.cpp` |
| Memory Limiter native worker (JNI) | `frameworks/base/services/core/jni/com_android_server_am_MemoryLimiter.cpp` |
| Memory Limiter config schema | `frameworks/base/services/core/xsd/memory-limiter-config/memory-limiter-config.xsd` |
| Memory Limiter design doc | `frameworks/base/services/core/java/com/android/server/am/MemoryLimiter.md` |
| LMKD statsd reporter (AMS) | `frameworks/base/services/core/java/com/android/server/am/LmkdStatsReporter.java` |
| lmkd protocol definitions | `system/memory/lmkd/include/lmkd.h` |
| Process reaper | `system/memory/lmkd/reaper.cpp` |
| Watchdog | `system/memory/lmkd/watchdog.cpp` |
| Kill statistics | `system/memory/lmkd/statslog.h` |
| PSI monitor library | `system/memory/lmkd/libpsi/psi.cpp` |
| PSI header | `system/memory/lmkd/libpsi/include/psi/psi.h` |
| ION allocator (legacy, no longer used by BufferAllocator) | `system/memory/libion/ion.c` |
| DMA-BUF heap allocator | `system/memory/libdmabufheap/BufferAllocator.cpp` |
| DMA-BUF heap include | `system/memory/libdmabufheap/include/BufferAllocator/BufferAllocator.h` |
| GraphicBufferAllocator | `frameworks/native/libs/ui/GraphicBufferAllocator.cpp` |
| GraphicBufferMapper | `frameworks/native/libs/ui/GraphicBufferMapper.cpp` |
| GraphicBuffer header | `frameworks/native/libs/ui/include/ui/GraphicBuffer.h` |
| libmemunreachable | `system/memory/libmemunreachable/MemUnreachable.cpp` |
| showmap tool | `system/memory/libmeminfo/tools/showmap.cpp` |
| procrank / librank | `system/memory/libmeminfo/tools/procrank.cpp` |
| smapinfo library | `system/memory/libmeminfo/libsmapinfo/smapinfo.cpp` |
| ProcessList (Java) | `frameworks/base/services/core/java/com/android/server/am/ProcessList.java` |
| AppProfiler (Java) | `frameworks/base/services/core/java/com/android/server/am/AppProfiler.java` |
| ComponentCallbacks2 | `frameworks/base/core/java/android/content/ComponentCallbacks2.java` |
| ActivityManagerService | `frameworks/base/services/core/java/com/android/server/am/ActivityManagerService.java` |
| libdmabufinfo | `system/memory/libmeminfo/libdmabufinfo/` |
| libmemevents | `system/memory/libmeminfo/libmemevents/` |
| procmem tool | `system/memory/libmeminfo/tools/procmem.cpp` |
| wsstop tool | `system/memory/libmeminfo/tools/wsstop.cpp` |
| cachestat Rust CLI tool | `system/memory/libmeminfo/tools/cachestat.rs` |
| libmeminfo_page_size SDK header | `system/memory/libmeminfo/include/meminfo/kernel_page_size.h` |
| amemdiff slab probe & runner | `system/memory/amemdiff/runnables/run_system_probe/system_probe_slab.py`, `system/memory/amemdiff/amemdiff.py` |
| Kernel telemetry eBPF programs | `system/bpfprogs/Android.bp` (`kernel_telemetry_bpfs`), `system/bpfprogs/include/bpf_telemetry.h` |
| Memtrack AIDL HAL & proxy | `hardware/interfaces/memtrack/aidl/android/hardware/memtrack/IMemtrack.aidl`, `system/memory/libmemtrack/memtrack.cpp`, `frameworks/native/services/memtrackproxy/MemtrackProxy.cpp` |
| Native stack unwinder | `system/unwinding/libunwindstack/` (covered in Chapter 58) |

---

## 8.14 Further Reading

For deeper exploration of the topics covered in this chapter:

### Kernel Documentation
- `Documentation/admin-guide/mm/` in the Linux kernel source -- comprehensive documentation on
  the kernel's memory management subsystem including zRAM, KSM, THP, and hugetlbfs.
- `Documentation/admin-guide/cgroup-v2.txt` -- cgroup v2 memory controller documentation.
- `Documentation/vm/` -- design documents for the kernel VM subsystem.

### Android-Specific Resources
- Android source documentation in `system/memory/lmkd/README.md` -- overview of lmkd design.
- `system/memory/mmd/README.md` -- the Memory Management Daemon design, the full `mmd.zram.*`
  property reference, and the idle-page tracking / writeback / recompression policies.
- `system/memory/guardian/README.md` -- the Process Memory Guardian daemon, its execution flow,
  and vendor configuration format.
- The Perfetto documentation at `https://perfetto.dev/docs/data-sources/memory-counters` for
  details on memory trace analysis.
- Android CDD (Compatibility Definition Document) memory requirements for different device
  categories.

### Academic and Industry References
- "Understanding the Linux Virtual Memory Manager" by Mel Gorman -- the definitive reference on
  Linux kernel memory management internals.
- ARM Architecture Reference Manual, sections on Memory Tagging Extension (MTE).
- "Scudo Hardened Allocator" design document in LLVM project documentation.
- Google's Project Zero blog posts on MTE deployment and effectiveness.

### Related AOSP Chapters
- Chapter 5 (Kernel) covers the kernel boot process and basic kernel subsystems.
- Chapter 7 (Bionic and Linker) covers the C library allocator (Scudo).
  It also covers the linker side of the 4 KB to 16 KB page-size transition (segment extension,
  alignment, compatibility property).
- Chapter 13 (Graphics Render Pipeline) covers how GraphicBuffer flows through the display
  pipeline.
- Chapter 18 (ART Runtime) covers garbage collection algorithms and managed heap internals.
- Chapter 29 (Power Management) covers the Process Memory Guardian daemon (pmgd) in Section 29.14.
  It also covers the interaction between memory management and power states (suspend, doze
  mode).
- Chapter 58 (Debugging Tools) covers additional debugging techniques including Perfetto and
  systrace integration.

---

## 8.15 Try It

This section provides hands-on exercises to explore Android's memory management in practice.

### Exercise 54.1: Observe lmkd in Action

Monitor lmkd's behavior on a running device:

```shell
# 1. Watch lmkd log output
adb logcat -s lowmemorykiller:* lmkd:*

# 2. Check current lmkd configuration
adb shell getprop | grep ro.lmk

# 3. View the minfree levels set by AMS
adb shell getprop sys.lmk.minfree_levels

# 4. Monitor PSI pressure in real-time
adb shell "while true; do cat /proc/pressure/memory; sleep 1; echo '---'; done"

# 5. See all processes sorted by oom_score_adj
adb shell "for p in /proc/[0-9]*/oom_score_adj; do \
  pid=\$(echo \$p | cut -d/ -f3); \
  score=\$(cat \$p 2>/dev/null); \
  name=\$(cat /proc/\$pid/cmdline 2>/dev/null | tr '\0' ' '); \
  echo \"\$score \$pid \$name\"; \
done" | sort -n
```

### Exercise 54.2: Analyze Memory with dumpsys

```shell
# 1. Get system-wide memory summary
adb shell dumpsys meminfo

# 2. Pick a specific app and analyze it
adb shell dumpsys meminfo com.android.systemui

# 3. Compare PSS vs RSS
adb shell dumpsys meminfo --oom

# 4. View procstats for background memory trends
adb shell dumpsys procstats --hours 3

# 5. Check Graphics buffer allocations
adb shell dumpsys SurfaceFlinger --vsync | head -50
adb shell dumpsys gpu
```

### Exercise 54.3: Profile Native Memory with heapprofd

```shell
# 1. Start heap profiling for a target app
adb shell perfetto \
  -c - --txt \
  -o /data/misc/perfetto-traces/heap_profile.perfetto-trace <<EOF
buffers: {
    size_kb: 65536
    fill_policy: RING_BUFFER
}
data_sources: {
    config {
        name: "android.heapprofd"
        target_buffer: 0
        heapprofd_config {
            sampling_interval_bytes: 4096
            process_cmdline: "com.android.systemui"
            shmem_size_bytes: 8388608
            block_client: true
        }
    }
}
duration_ms: 10000
EOF

# 2. Pull the trace
adb pull /data/misc/perfetto-traces/heap_profile.perfetto-trace .

# 3. Open in Perfetto UI: https://ui.perfetto.dev/
# Navigate to the "Heap Profile" track
# Use flamegraph view to identify allocation hotspots
```

### Exercise 54.4: Explore zRAM

```shell
# 1. Check zRAM configuration
adb shell cat /sys/block/zram0/comp_algorithm
adb shell cat /sys/block/zram0/disksize

# 2. Check zRAM usage statistics
adb shell cat /sys/block/zram0/mm_stat
# Fields: orig_data_size compr_data_size mem_used_total ...

# 3. Calculate compression ratio
adb shell "mm_stat=\$(cat /sys/block/zram0/mm_stat); \
  orig=\$(echo \$mm_stat | awk '{print \$1}'); \
  compr=\$(echo \$mm_stat | awk '{print \$2}'); \
  echo \"Original: \$orig bytes\"; \
  echo \"Compressed: \$compr bytes\"; \
  echo \"Ratio: \$(echo \"scale=2; \$orig / \$compr\" | bc):1\""

# 4. Monitor swap activity
adb shell vmstat 1 10
# Watch the si (swap in) and so (swap out) columns
```

### Exercise 54.4b: Inspect mmd (Android 17+)

```shell
# 1. Is mmd managing zRAM on this device?
adb shell getprop mmd.enabled_aconfig
adb shell getprop mmd.zram.enabled
adb shell getprop mmd.setup_complete

# 2. View mmd's effective zRAM configuration
adb shell getprop | grep '\[mmd.zram'

# 3. Confirm the mmd Binder service is registered
adb shell dumpsys -l | grep -w mmd
adb shell service check mmd

# 4. Watch mmd's maintenance activity
adb logcat -s mmd:*

# 5. Inspect writeback/recompression policy knobs
adb shell getprop | grep 'mmd.zram.writeback'
adb shell getprop | grep 'mmd.zram.recompression'
```

### Exercise 54.5: Detect Unreachable Memory

```shell
# 1. Enable unreachable memory detection for a debug build
adb shell setprop libc.debug.malloc.options "backtrace"

# 2. Trigger a leak report for a process
adb shell dumpsys -t 600 meminfo --unreachable $(adb shell pidof com.android.systemui)

# 3. Interpret the output:
# - "X bytes in Y unreachable allocations" = potential leaks
# - Backtrace shows where the leaked memory was allocated
# - "referencing Z unreachable bytes" = transitive leak graph
```

### Exercise 54.6: Experiment with Memory Cgroups

```shell
# 1. Check cgroup version in use
adb shell mount | grep cgroup

# 2. List memory cgroup hierarchy
adb shell ls /dev/memcg/apps/

# 3. Check a specific app's memory usage in its cgroup
adb shell "uid=\$(dumpsys package com.android.settings | \
  grep userId= | head -1 | awk -F= '{print \$2}'); \
  echo \"UID: \$uid\"; \
  cat /dev/memcg/apps/uid_\$uid/memory.usage_in_bytes 2>/dev/null || \
  echo 'Cgroup not found (check if per-app memcg is enabled)'"

# 4. View cgroup memory statistics
adb shell cat /dev/memcg/apps/memory.stat
```

### Exercise 54.7: Monitor Graphics Memory

```shell
# 1. Check DMA-BUF allocation summary
adb shell cat /proc/dma_buf/bufinfo 2>/dev/null || \
  echo "DMA-BUF debug info not available"

# 2. View GraphicBuffer allocations
adb shell dumpsys SurfaceFlinger | grep -A 20 "GraphicBufferAllocator"

# 3. Check GPU memory usage
adb shell dumpsys gpu

# 4. List DMA-BUF heaps available on this device
adb shell ls /dev/dma_heap/
```

### Exercise 54.8: Trigger and Observe onTrimMemory

Create a test application with the following code:

```java
public class MemoryTestActivity extends Activity {
    private static final String TAG = "MemoryTest";
    private List<byte[]> memoryHog = new ArrayList<>();

    @Override
    public void onTrimMemory(int level) {
        super.onTrimMemory(level);
        String levelName;
        switch (level) {
            case TRIM_MEMORY_RUNNING_MODERATE: levelName = "RUNNING_MODERATE"; break;
            case TRIM_MEMORY_RUNNING_LOW: levelName = "RUNNING_LOW"; break;
            case TRIM_MEMORY_RUNNING_CRITICAL: levelName = "RUNNING_CRITICAL"; break;
            case TRIM_MEMORY_UI_HIDDEN: levelName = "UI_HIDDEN"; break;
            case TRIM_MEMORY_BACKGROUND: levelName = "BACKGROUND"; break;
            case TRIM_MEMORY_MODERATE: levelName = "MODERATE"; break;
            case TRIM_MEMORY_COMPLETE: levelName = "COMPLETE"; break;
            default: levelName = "UNKNOWN(" + level + ")"; break;
        }
        Log.w(TAG, "onTrimMemory: " + levelName);

        // Release memory based on level
        if (level >= TRIM_MEMORY_BACKGROUND) {
            memoryHog.clear();
            Log.w(TAG, "Released all cached memory");
        }
    }
}
```

Then observe:

```shell
# Monitor trim callbacks
adb logcat -s MemoryTest:* ActivityManager:* lowmemorykiller:*

# Force a trim callback
adb shell am send-trim-memory com.example.memorytest RUNNING_LOW

# Navigate away from the app and watch for UI_HIDDEN
# Open multiple other apps to increase pressure
```

### Exercise 54.9: Examine MTE on Supported Hardware

```shell
# 1. Check if MTE is available
adb shell cat /proc/cpuinfo | grep -i mte

# 2. Check tagged-address use for a process (untag_mask != all-ones
#    means tagged addresses are enabled; the per-process MTE mode is
#    queried via PR_GET_TAGGED_ADDR_CTRL or the memtag properties)
adb shell cat /proc/$(adb shell pidof com.android.systemui)/status | grep untag_mask

# 3. Check system-wide MTE configuration
adb shell getprop persist.arm64.memtag.default

# 4. Check per-process MTE overrides
adb shell getprop | grep memtag.process
```

### Exercise 54.10: Trace Memory with Perfetto

```shell
# 1. Create a Perfetto trace config for comprehensive memory analysis
cat > /tmp/mem_trace_config.txt << 'CONFIGEOF'
buffers: {
    size_kb: 65536
    fill_policy: RING_BUFFER
}

# System-wide memory counters
data_sources: {
    config {
        name: "linux.sys_stats"
        target_buffer: 0
        sys_stats_config {
            meminfo_period_ms: 500
            meminfo_counters: MEMINFO_MEM_TOTAL
            meminfo_counters: MEMINFO_MEM_FREE
            meminfo_counters: MEMINFO_MEM_AVAILABLE
            meminfo_counters: MEMINFO_CACHED
            meminfo_counters: MEMINFO_SWAP_CACHED
            meminfo_counters: MEMINFO_ACTIVE
            meminfo_counters: MEMINFO_INACTIVE
            meminfo_counters: MEMINFO_SWAP_TOTAL
            meminfo_counters: MEMINFO_SWAP_FREE
            meminfo_counters: MEMINFO_DIRTY
            vmstat_period_ms: 500
            vmstat_counters: VMSTAT_PGSCAN_KSWAPD
            vmstat_counters: VMSTAT_PGSCAN_DIRECT
            vmstat_counters: VMSTAT_PGFAULT
            vmstat_counters: VMSTAT_PGMAJFAULT
            vmstat_counters: VMSTAT_WORKINGSET_REFAULT
            stat_period_ms: 500
        }
    }
}

# Per-process memory stats
data_sources: {
    config {
        name: "linux.process_stats"
        target_buffer: 0
        process_stats_config {
            scan_all_processes_on_start: true
            proc_stats_poll_ms: 2000
        }
    }
}

# LMK events via atrace
data_sources: {
    config {
        name: "linux.ftrace"
        target_buffer: 0
        ftrace_config {
            atrace_categories: "am"
            atrace_categories: "dalvik"
            atrace_apps: "*"
        }
    }
}

duration_ms: 60000
CONFIGEOF

# 2. Push config and start trace
adb push /tmp/mem_trace_config.txt /data/local/tmp/
adb shell perfetto \
  -c /data/local/tmp/mem_trace_config.txt \
  -o /data/misc/perfetto-traces/memory_analysis.perfetto-trace

# 3. While tracing, launch several apps to create memory pressure
# (manually open apps on the device)

# 4. Pull and analyze
adb pull /data/misc/perfetto-traces/memory_analysis.perfetto-trace .
echo "Open the trace at https://ui.perfetto.dev/"
echo "Look for:"
echo "  - Memory counter tracks (MemFree, SwapFree, etc.)"
echo "  - Process memory RSS/PSS trends"
echo "  - LMK kill events in the timeline"
echo "  - Correlation between memory drops and process kills"
```

### Exercise 54.11: Analyze DMA-BUF Allocations

```shell
# 1. Check what DMA-BUF heaps are available
adb shell ls -la /dev/dma_heap/

# 2. View all DMA-BUF allocations system-wide
adb shell "cat /proc/dma_buf/bufinfo 2>/dev/null | head -50"

# 3. Check per-process DMA-BUF usage
adb shell "for pid in $(ls /proc/ | grep '^[0-9]'); do \
  dma_size=0; \
  if [ -d /proc/$pid/fdinfo ]; then \
    for fd in /proc/$pid/fdinfo/*; do \
      size=$(grep -s 'size:' $fd | awk '{print $2}'); \
      exp=$(grep -s 'exp_name:' $fd | awk '{print $2}'); \
      if [ -n '$exp' ] && [ -n '$size' ]; then \
        dma_size=$((dma_size + size)); \
      fi; \
    done; \
    if [ $dma_size -gt 0 ]; then \
      name=$(cat /proc/$pid/cmdline 2>/dev/null | tr '\0' ' '); \
      echo \"$pid ($name): $((dma_size / 1024)) KB DMA-BUF\"; \
    fi; \
  fi; \
done 2>/dev/null | sort -t: -k2 -n -r | head -20"

# 4. Monitor GraphicBufferAllocator state
adb shell dumpsys SurfaceFlinger | \
  sed -n '/GraphicBufferAllocator/,/^$/p'
```

### Exercise 54.12: Investigate Process OOM Scores in Real-Time

```shell
# 1. Create a monitoring script
cat > /tmp/oom_monitor.sh << 'SCRIPTEOF'
#!/system/bin/sh
echo "=== OOM Score Monitor ==="
echo "Press Ctrl+C to stop"
echo ""
while true; do
    echo "--- $(date) ---"
    printf "%-8s %-6s %-40s\n" "OOM_ADJ" "PID" "PROCESS"
    echo "-------- ------ ----------------------------------------"

    for p in /proc/[0-9]*/oom_score_adj; do
        pid=$(echo $p | cut -d/ -f3)
        score=$(cat $p 2>/dev/null)
        if [ -n "$score" ]; then
            name=$(cat /proc/$pid/cmdline 2>/dev/null | tr '\0' ' ' | cut -c1-40)
            if [ -n "$name" ]; then
                printf "%-8s %-6s %-40s\n" "$score" "$pid" "$name"
            fi
        fi
    done | sort -n | tail -30

    echo ""
    echo "Memory: $(grep MemFree /proc/meminfo) | $(grep SwapFree /proc/meminfo)"
    echo "PSI: $(cat /proc/pressure/memory | head -1)"
    echo ""
    sleep 5
done
SCRIPTEOF

adb push /tmp/oom_monitor.sh /data/local/tmp/
adb shell chmod 755 /data/local/tmp/oom_monitor.sh
adb shell /data/local/tmp/oom_monitor.sh
```

### Exercise 54.13: Compare Memory Metrics

```shell
# Compare PSS, RSS, USS, and VSS for a single process
adb shell "pid=\$(pidof com.android.systemui); \
  echo '=== Memory Metrics for SystemUI (PID: '\$pid') ==='; \
  echo ''; \
  echo '--- From /proc/'\$pid'/status ---'; \
  grep -E 'VmSize|VmRSS|VmSwap|VmPeak|VmHWM|RssAnon|RssFile|RssShmem' \
    /proc/\$pid/status; \
  echo ''; \
  echo '--- From /proc/'\$pid'/statm (in pages) ---'; \
  statm=\$(cat /proc/\$pid/statm); \
  echo 'Total: '\$(echo \$statm | awk '{print \$1}')'  '; \
  echo 'RSS:   '\$(echo \$statm | awk '{print \$2}')'  '; \
  echo 'Shared:'\$(echo \$statm | awk '{print \$3}')'  '; \
  echo ''; \
  echo '--- From smaps_rollup ---'; \
  cat /proc/\$pid/smaps_rollup 2>/dev/null; \
  echo ''; \
  echo '--- From dumpsys meminfo ---'; \
  dumpsys meminfo \$pid | head -30"
```

### Exercise 54.14: Build a Memory Pressure Experiment

Write a shell script that creates controlled memory pressure and observes the system's response:

```shell
#!/system/bin/sh
# memory_pressure_test.sh
# WARNING: This will kill background apps. Run on a test device only.

echo "=== Memory Pressure Experiment ==="
echo "Starting baseline measurement..."

# Record baseline
BASELINE_FREE=$(cat /proc/meminfo | grep MemFree | awk '{print $2}')
BASELINE_CACHED=$(cat /proc/meminfo | grep "^Cached:" | awk '{print $2}')
echo "Baseline - Free: ${BASELINE_FREE} kB, Cached: ${BASELINE_CACHED} kB"

# Monitor PSI and lmk events in background
cat /proc/pressure/memory &
PSI_PID=$!

# Record lmkd kills
logcat -b events -s lowmemorykiller:* &
LOG_PID=$!

echo "Creating memory pressure (allocating anonymous pages)..."
# Use dd to consume memory (each block is 1MB)
for i in $(seq 1 100); do
    dd if=/dev/zero bs=1M count=1 2>/dev/null | cat > /dev/null &
    sleep 0.1
    FREE=$(cat /proc/meminfo | grep MemFree | awk '{print $2}')
    CACHED=$(cat /proc/meminfo | grep "^Cached:" | awk '{print $2}')
    echo "[$i] Free: ${FREE} kB, Cached: ${CACHED} kB"

    if [ "$FREE" -lt 50000 ]; then
        echo "Stopping - free memory critically low"
        break
    fi
done

# Cleanup
kill $PSI_PID $LOG_PID 2>/dev/null
echo "=== Experiment Complete ==="
```

### Exercise 54.15: Investigate lmkd Kill History

```shell
# 1. Parse recent lmkd kills from the event log
adb shell logcat -b events -d | grep lowmemorykiller | tail -20

# 2. Get detailed kill statistics
adb shell "logcat -b main -d | grep -E 'Kill.*oom_score_adj|lowmemorykiller' | tail -20"

# 3. Query lmkd kill counts via its socket interface
# (This requires a custom tool: lmkd_get_kill_count() in
#  system/memory/lmkd/liblmkd_utils.cpp sends the LMK_GETKILLCNT
#  command over the lmkd control socket and returns the count)

# 4. Analyze the pattern: what oom_adj levels are being killed?
adb shell "logcat -b main -d | grep 'Kill.*oom_score_adj' | \
  sed 's/.*oom_score_adj \([0-9]*\).*/\1/' | sort | uniq -c | sort -rn"

# 5. Check how much memory was freed by each kill
adb shell "logcat -b main -d | grep 'Kill.*to free' | \
  sed 's/.*to free \([0-9]*\)kB.*/\1/' | \
  awk '{sum+=\$1; count++} END {print \"Total freed: \" sum \"kB in \" count \" kills\"}'"
```

### Exercise 54.16: Memory Stress Testing with memtest

```shell
# Build and push a simple memory stress tool
cat > /tmp/memstress.c << 'CEOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mman.h>

int main(int argc, char *argv[]) {
    size_t chunk_mb = 10;
    size_t max_mb = 500;
    size_t total = 0;

    if (argc > 1) max_mb = atoi(argv[1]);
    if (argc > 2) chunk_mb = atoi(argv[2]);

    printf("Memory stress: allocating up to %zu MB in %zu MB chunks\n",
           max_mb, chunk_mb);

    while (total < max_mb) {
        size_t size = chunk_mb * 1024 * 1024;
        void *p = mmap(NULL, size, PROT_READ | PROT_WRITE,
                        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p == MAP_FAILED) {
            printf("mmap failed at %zu MB\n", total);
            break;
        }
        // Touch every page to make it resident
        memset(p, 0xAA, size);
        total += chunk_mb;
        printf("Allocated %zu MB (total: %zu MB)\n", chunk_mb, total);

        // Read memory state
        FILE *f = fopen("/proc/meminfo", "r");
        if (f) {
            char line[256];
            while (fgets(line, sizeof(line), f)) {
                if (strncmp(line, "MemFree:", 8) == 0 ||
                    strncmp(line, "SwapFree:", 9) == 0) {
                    printf("  %s", line);
                }
            }
            fclose(f);
        }
        usleep(500000); // 500ms between allocations
    }

    printf("Holding %zu MB. Press Enter to release...\n", total);
    getchar();
    return 0;
}
CEOF

# Cross-compile for Android (requires NDK)
# $NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android30-clang \
#   -o /tmp/memstress /tmp/memstress.c -static

# Alternatively, use a pre-built test:
echo "Use 'adb shell am start-activity' to launch multiple heavy apps"
echo "Monitor with: adb logcat -s lowmemorykiller:* lmkd:*"
```

### Exercise 54.17: Audit Memory Security Features

```shell
# 1. Check which security features are active
echo "=== Memory Security Audit ==="

# MTE status
adb shell "cat /proc/cpuinfo | grep -c 'mte' && \
  echo 'MTE: Hardware available' || echo 'MTE: Not available'"

# GWP-ASan status (properties always carry a scope suffix:
# .system_default, .app_default, or .<process basename>)
adb shell "getprop libc.debug.gwp_asan.max_allocs.system_default"
adb shell "getprop libc.debug.gwp_asan.process_sampling.system_default"

# Scudo configuration
adb shell "cat /proc/\$(pidof com.android.systemui)/maps | \
  grep -c 'scudo' && echo 'Scudo: Active' || echo 'Scudo: Not detected'"

# ASLR status
adb shell "cat /proc/sys/kernel/randomize_va_space"
# 2 = Full randomization (expected)

# Stack canary (compile-time, verify with binary inspection)
adb shell "readelf -s /system/bin/surfaceflinger 2>/dev/null | \
  grep -c '__stack_chk_fail' && \
  echo 'Stack canaries: Present' || echo 'Stack canaries: Check manually'"

# SELinux status
adb shell getenforce

echo ""
echo "=== Per-Process Tagged-Address Status ==="
# The kernel exposes only untag_mask in /proc/<pid>/status; an untag_mask
# with the top byte cleared means tagged addresses are in use.
adb shell "for p in /proc/[0-9]*/status; do \
  pid=\$(echo \$p | cut -d/ -f3); \
  tagged=\$(grep 'untag_mask' \$p 2>/dev/null); \
  if [ -n \"\$tagged\" ]; then \
    name=\$(cat /proc/\$pid/cmdline 2>/dev/null | tr '\0' ' ' | cut -c1-30); \
    echo \"PID \$pid (\$name): \$tagged\"; \
  fi; \
done 2>/dev/null | head -20"
```

---

## Summary

Android's memory management is a sophisticated multi-layered system that spans from hardware
page tables to Java application callbacks. The key components covered in this chapter:

```mermaid
graph TD
    subgraph "Hardware Layer"
        MMU["MMU / Page Tables"]
        MTE_HW["MTE (ARMv8.5+)"]
        TLB["TLB Cache"]
    end

    subgraph "Kernel Layer"
        VMM["Virtual Memory Manager"]
        PageCache["Page Cache"]
        Zones["Memory Zones"]
        zRAM["zRAM<br/>(compressed swap)"]
        DMABUF["DMA-BUF Heaps"]
        Memfd["memfd / ashmem"]
        PSI["PSI Framework"]
        Cgroups["Memory Cgroups"]
        KSM_K["KSM"]
    end

    subgraph "Native Layer"
        Scudo["Scudo Allocator"]
        GWPASan["GWP-ASan"]
        LMKD["lmkd<br/>(kill decisions)"]
        MMD["mmd<br/>(zRAM management)"]
        PMGD["pmgd<br/>(per-process guard)"]
        Gralloc["Gralloc HAL"]
        LibMem["libmemunreachable"]
        Heapprofd["heapprofd"]
    end

    subgraph "Framework Layer"
        AMS["ActivityManagerService"]
        ProcList["ProcessList"]
        AppProfiler_f["AppProfiler"]
        Dumpsys["dumpsys meminfo"]
    end

    subgraph "App Layer"
        TrimMem["onTrimMemory()"]
        ART_GC["ART Garbage Collector"]
        HWBuffer["HardwareBuffer"]
    end

    MMU --> VMM
    MTE_HW --> Scudo
    VMM --> PageCache
    VMM --> Zones
    VMM --> zRAM
    VMM --> DMABUF
    PSI --> LMKD
    Cgroups --> LMKD
    Cgroups --> PMGD
    zRAM --> MMD
    MMD --> zRAM
    LMKD --> AMS
    DMABUF --> Gralloc
    AMS --> ProcList
    AMS --> AppProfiler_f
    AMS --> MMD
    ProcList --> TrimMem
    Gralloc --> HWBuffer
```

The critical takeaways:

1. **lmkd is the guardian** -- it continuously monitors memory pressure via PSI and makes kill
   decisions to prevent system-wide OOM conditions.

2. **OOM scores create a kill hierarchy** -- from native daemons (never killed) through
   foreground apps (rarely killed) to cached processes (killed first).

3. **zRAM extends effective RAM** -- by compressing swap pages in memory, Android devices
   can hold more data than their physical RAM would otherwise allow. On Android 17 the `mmd`
   daemon owns zRAM setup and maintenance (and adds per-process writeback/prefetch).
   Separately, `pmgd` adds per-process memory enforcement alongside lmkd's system-wide kills.

4. **Graphics memory is special** -- the DMA-BUF/ION/Gralloc stack handles the complex
   requirements of sharing memory between CPU, GPU, and other hardware accelerators.

5. **Developers have agency** -- proper implementation of `onTrimMemory()` callbacks can
   significantly improve the user experience by reducing the need for process kills.

6. **Security is built in** -- MTE, GWP-ASan, KASAN, and Scudo provide multiple layers of
   defense against memory corruption vulnerabilities.

---

### Architectural Principles

The design of Android's memory management reflects several core principles:

**1. Proactive over reactive**: lmkd does not wait for the kernel's OOM killer, which is a last
resort and can kill critical processes. Instead, lmkd proactively monitors pressure and kills
processes before the situation becomes critical.

**2. Importance-ordered killing**: The OOM score system ensures that the user's experience is
preserved -- foreground apps are protected while cached background processes are sacrificed first.

**3. Cooperative memory management**: The `onTrimMemory()` callback system gives apps the
opportunity to release memory voluntarily. This is more efficient than killing, because the process
does not need to be restarted.

**4. Defense in depth for security**: MTE, GWP-ASan, KASAN, and Scudo provide overlapping layers
of protection. No single mechanism is relied upon exclusively.

**5. Hardware-software co-design**: Features like MTE require hardware support but are deeply
integrated into the software stack (Scudo, compiler, kernel). The DMA-BUF system similarly bridges
hardware capabilities with software allocation policies.

**6. Transparency and observability**: Extensive profiling tools (dumpsys, heapprofd, Perfetto,
showmap, libmemunreachable) ensure that memory behavior can be understood and debugged at every
level.

### Common Pitfalls

| Pitfall | Symptom | Solution |
|---|---|---|
| Not implementing `onTrimMemory()` | App killed frequently in background | Implement trim callbacks to release caches |
| Holding references to Activities | Dalvik heap grows unbounded | Use WeakReference, avoid static Activity refs |
| Native memory leak | Native Heap grows over time | Use heapprofd to find allocation site |
| Bitmap cache not bounded | Private Dirty very high | Use LruCache with size limit |
| Too many background services | App has high oom_adj yet consumes memory | Use WorkManager instead of persistent services |
| Large JNI global references | Non-moving space grows | Release global refs when no longer needed |
| DMA-BUF leak | Graphics memory grows | Ensure GraphicBuffer release on surface destruction |
| Thread stack accumulation | Stack memory grows with thread count | Use thread pools with bounded size |
