#include "CCheerVibeDSP.h"

#include <ctype.h>
#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>

// MARK: - Pure-C IOKit System Power (Sleep/Wake) Monitor

struct cv_power_monitor {
    io_connect_t             root_port;
    IONotificationPortRef    notify_port;
    io_object_t              notifier;
    cv_power_wake_callback_t on_wake;
    void                    *context;
};

static void power_callback(
    void *refcon,
    io_service_t service,
    natural_t message_type,
    void *message_argument
) {
    (void)service;
    cv_power_monitor_t *mon = (cv_power_monitor_t *)refcon;
    if (mon == NULL) return;

    switch (message_type) {
    case kIOMessageCanSystemSleep:
    case kIOMessageSystemWillSleep:
        IOAllowPowerChange(mon->root_port, (long)message_argument);
        break;
    case kIOMessageSystemHasPoweredOn:
        if (mon->on_wake != NULL) {
            mon->on_wake(mon->context);
        }
        break;
    default:
        break;
    }
}

cv_power_monitor_t *cv_power_monitor_start(
    dispatch_queue_t queue,
    cv_power_wake_callback_t on_wake,
    void *context
) {
    cv_power_monitor_t *mon = (cv_power_monitor_t *)calloc(1, sizeof(cv_power_monitor_t));
    if (mon == NULL) return NULL;

    mon->on_wake = on_wake;
    mon->context = context;
    mon->root_port = IORegisterForSystemPower(mon, &mon->notify_port, power_callback, &mon->notifier);
    if (mon->root_port == IO_OBJECT_NULL || mon->notify_port == NULL) {
        free(mon);
        return NULL;
    }

    IONotificationPortSetDispatchQueue(mon->notify_port, queue);
    return mon;
}

void cv_power_monitor_stop(cv_power_monitor_t *monitor) {
    if (monitor == NULL) return;
    if (monitor->notifier != IO_OBJECT_NULL) {
        (void)IODeregisterForSystemPower(&monitor->notifier);
        monitor->notifier = IO_OBJECT_NULL;
    }
    if (monitor->root_port != IO_OBJECT_NULL) {
        (void)IOServiceClose(monitor->root_port);
        monitor->root_port = IO_OBJECT_NULL;
    }
    if (monitor->notify_port != NULL) {
        IONotificationPortDestroy(monitor->notify_port);
        monitor->notify_port = NULL;
    }
    free(monitor);
}

// MARK: - Zero-Allocation, Zero-ICU ISO-8601 UTC Timestamp Formatting

size_t cv_format_iso8601_utc(int64_t epoch_sec, int32_t millis, char *buf, size_t buf_size) {
    if (buf == NULL || buf_size < 25) return 0;

    if (millis < 0) millis = 0;
    if (millis > 999) millis = 999;

    time_t sec = (time_t)epoch_sec;
    struct tm utc_tm;
    if (gmtime_r(&sec, &utc_tm) == NULL) {
        buf[0] = '\0';
        return 0;
    }

    int n = snprintf(
        buf,
        buf_size,
        "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
        utc_tm.tm_year + 1900,
        utc_tm.tm_mon + 1,
        utc_tm.tm_mday,
        utc_tm.tm_hour,
        utc_tm.tm_min,
        utc_tm.tm_sec,
        millis
    );
    if (n < 0 || (size_t)n >= buf_size) {
        buf[0] = '\0';
        return 0;
    }
    return (size_t)n;
}

size_t cv_format_iso8601_utc_now(char *buf, size_t buf_size) {
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) != 0) {
        if (buf != NULL && buf_size > 0) buf[0] = '\0';
        return 0;
    }
    return cv_format_iso8601_utc((int64_t)ts.tv_sec, (int32_t)(ts.tv_nsec / 1000000L), buf, buf_size);
}

// MARK: - Pure-C libproc Official CheerVibe.app Detector (Zero AppKit)

static bool contains_case_insensitive(const char *haystack, const char *needle) {
    if (haystack == NULL || needle == NULL || needle[0] == '\0') return false;
    size_t nlen = strlen(needle);
    for (const char *p = haystack; *p != '\0'; p++) {
        size_t i = 0;
        while (i < nlen && p[i] != '\0'
               && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            i++;
        }
        if (i == nlen) return true;
    }
    return false;
}

static bool equals_case_insensitive(const char *a, const char *b) {
    if (a == NULL || b == NULL) return false;
    while (*a != '\0' && *b != '\0') {
        if (tolower((unsigned char)*a) != tolower((unsigned char)*b)) return false;
        a++;
        b++;
    }
    return *a == '\0' && *b == '\0';
}

bool cv_is_official_cheervibe_exec_path(const char *path) {
    if (path == NULL || path[0] == '\0') return false;

    const char *slash = strrchr(path, '/');
    const char *base = (slash != NULL) ? (slash + 1) : path;

    // Explicitly exclude our own CLI / daemon executables
    if (equals_case_insensitive(base, "cv") || equals_case_insensitive(base, "cvd")) {
        return false;
    }
    if (contains_case_insensitive(path, "/cheervibe-cli/")) {
        return false;
    }

    // Match official CheerVibe.app bundle or CheerVibe executable
    if (contains_case_insensitive(path, "/cheervibe.app/contents/macos/")) {
        return true;
    }
    if (equals_case_insensitive(base, "cheervibe")) {
        return true;
    }
    return false;
}

int32_t cv_find_official_cheervibe_pid(char *out_path, size_t out_path_size) {
    if (out_path != NULL && out_path_size > 0) {
        out_path[0] = '\0';
    }

    pid_t stack_pids[2048];
    // On macOS, proc_listallpids() returns the NUMBER of PIDs, not bytes.
    int count = proc_listallpids(stack_pids, (int)sizeof(stack_pids));
    if (count <= 0) return 0;
    if (count > 2048) count = 2048;

    const pid_t self_pid = getpid();
    char pathbuf[PROC_PIDPATHINFO_MAXSIZE];

    for (int i = 0; i < count; i++) {
        pid_t pid = stack_pids[i];
        if (pid <= 0 || pid == self_pid) continue;

        int plen = proc_pidpath(pid, pathbuf, sizeof(pathbuf));
        if (plen <= 0) continue;

        if (cv_is_official_cheervibe_exec_path(pathbuf)) {
            if (out_path != NULL && out_path_size > 0) {
                (void)snprintf(out_path, out_path_size, "%s", pathbuf);
            }
            return (int32_t)pid;
        }
    }

    return 0;
}
