#pragma once

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct HushpinCapture HushpinCapture;

enum HushpinCaptureState {
    HUSHPIN_CAPTURE_RECORDING = 0,
    HUSHPIN_CAPTURE_STOPPED = 2,
    HUSHPIN_CAPTURE_FAILED = 3,
};

/// Live chunks are 16 kHz mono float WAV files named chunk-NNNNNN-{system,microphone}.wav in live_chunk_dir,
/// sharing the archive's session-relative timeline. Pass NULL live_chunk_dir to disable live chunks.
HushpinCapture *hushpin_capture_start(const char *system_path, const char *microphone_path, const char *log_path,
                                      const char *live_chunk_dir, double live_chunk_seconds,
                                      char *error_buffer, size_t error_buffer_len);

/// Idempotent and bounded: stops the stream unless it already ended, then always tries to close the archive tracks
/// and the last partial live chunk. Returns -1 with cleanup problems only; read the first capture failure with
/// hushpin_capture_copy_failure.
int hushpin_capture_stop(HushpinCapture *capture, char *error_buffer, size_t error_buffer_len);

/// HUSHPIN_CAPTURE_FAILED once a stream or archive-writer failure occurred; the message is readable first.
int hushpin_capture_state(HushpinCapture *capture);

/// Copies the first capture failure. Returns 1 when there is one.
int hushpin_capture_copy_failure(HushpinCapture *capture, char *buffer, size_t length);

/// Copies the followed microphone's name and the latest switching problem (empty when none). Returns 1 on a problem.
int hushpin_capture_microphone_status(HushpinCapture *capture, char *device, size_t device_len, char *problem, size_t problem_len);

/// 1 when a microphone buffer arrived within the last two seconds.
int hushpin_capture_microphone_available(HushpinCapture *capture);

/// Number of finalized live chunks; chunks 1..N are complete on disk.
long long hushpin_capture_live_chunks_ready(HushpinCapture *capture);

/// 1 when a live chunk could not be written; archive capture continues.
int hushpin_capture_live_failed(HushpinCapture *capture);

void hushpin_capture_deinit(HushpinCapture *capture);

/// Test support: same as hushpin_capture_start, without ScreenCaptureKit.
HushpinCapture *hushpin_capture_test_start(const char *system_path, const char *microphone_path, const char *log_path,
                                           const char *live_chunk_dir, double live_chunk_seconds,
                                           char *error_buffer, size_t error_buffer_len);
/// Test support: appends synthetic system (microphone=0) or microphone audio at session time start_seconds.
void hushpin_capture_test_feed(HushpinCapture *capture, int microphone, double start_seconds, double seconds);
/// Test support: injects a capture failure, as a stream stop when stream_ended is set.
void hushpin_capture_test_fail(HushpinCapture *capture, const char *message, int stream_ended);

/// Starts watching for system sleep (once per process; capture start calls it).
void hushpin_power_watch_start(void);

/// 1 once macOS announced it will sleep. Recording should end; sleep waits for hushpin_power_allow_sleep
/// or a 20-second fallback.
int hushpin_power_sleep_requested(void);

/// Lets a pending sleep proceed. Call after audio files are closed. No-op when nothing is pending.
void hushpin_power_allow_sleep(void);

#ifdef __cplusplus
}
#endif
