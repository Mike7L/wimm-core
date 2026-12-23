// The Rust core's note reads (Rust/crates/wimm-core/src/studio.rs), linked into
// the app and its notification extension for a physical iPhone only. Used by
// Sources/WimmPhoneRelay/PhoneNotesCore.swift.
#pragma clang assume_nonnull begin

typedef struct WimmCore WimmCore;

WimmCore *_Nullable wimm_core_open_v1(const char *base);
char *_Nullable wimm_core_call_v1(WimmCore *core, const char *request);
void wimm_core_free_v1(char *reply);
void wimm_core_close_v1(WimmCore *core);

#pragma clang assume_nonnull end
