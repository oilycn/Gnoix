#ifndef SideFFITypes_h
#define SideFFITypes_h

#include <stdint.h>
#include <stdlib.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct IdeviceFfiError {
    int32_t code;
    int32_t sub_code;
    const char *message;
} IdeviceFfiError;

typedef enum AfcFopenMode {
    AfcRdOnly = 1,
    AfcRw = 2,
    AfcWrOnly = 3,
    AfcWr = 4,
    AfcAppend = 5,
    AfcRdAppend = 6,
} AfcFopenMode;

typedef enum TunnelFailureKind {
    TunnelFailureNone = 0,
    TunnelFailureRsdUnreachable = 1,
    TunnelFailurePairVerify = 2,
    TunnelFailureHostsRefused = 3,
    TunnelFailureTimeout = 4,
    TunnelFailureTlsHandshake = 5,
    TunnelFailureOther = 6,
} TunnelFailureKind;

typedef void *plist_t;

// MARK: - RemotePairing Host 配对桥接类型
typedef void (*SIPairReadyCb)(void *ctx,
                              const char *service_id,
                              uint16_t port,
                              const char *const *txt_keys,
                              const char *const *txt_vals,
                              size_t txt_count);

typedef void (*SIPairPinCb)(const char *pin, void *ctx);

typedef struct SIPairResult {
    char *error;
    char *device_name;
    char *device_model;
    char *device_udid;
    char *pairing_file_path;
    char *host_alt_irk_hex;
} SIPairResult;

// MARK: - 开源 IDevice.framework RemotePairing Host 类型（对应 idevice.h）
typedef void (*IDevicePairableHostPinCb)(const char *pin, void *context);

typedef struct RpPairingPeerDeviceC {
    char *account_id;
    uint8_t alt_irk[16];
    char *model;
    char *name;
    char *udid;
} RpPairingPeerDeviceC;

#ifdef __cplusplus
}
#endif

#endif /* SideFFITypes_h */
