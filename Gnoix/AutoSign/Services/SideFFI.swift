import Foundation

/// SideInstallerFFI 动态符号解析器
/// 避免与静态链接库 libimobiledevice.a 中的同名 C 符号（如 afc_*, plist_* 等）发生符号劫持冲突
enum SideFFI {
    // MARK: - AFC & HouseArrest 符号
    typealias FnConnectRsd = @convention(c) (OpaquePointer, OpaquePointer, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnMakeDirectory = @convention(c) (OpaquePointer, UnsafePointer<CChar>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnFileOpen = @convention(c) (OpaquePointer, UnsafePointer<CChar>, AfcFopenMode, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnFileWrite = @convention(c) (OpaquePointer, UnsafeRawPointer, Int) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnFileClose = @convention(c) (OpaquePointer) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnClientFree = @convention(c) (OpaquePointer) -> Void
    /// 与 IDevice.framework/Headers/idevice.h 中的 struct AfcFileInfo 二进制布局完全一致
    struct RawAfcFileInfo {
        var size: Int = 0
        var blocks: Int = 0
        var creation: Int64 = 0
        var modified: Int64 = 0
        var st_nlink: UnsafeMutablePointer<CChar>? = nil
        var st_ifmt: UnsafeMutablePointer<CChar>? = nil
        var st_link_target: UnsafeMutablePointer<CChar>? = nil
    }

    typealias FnAfcListDirectory = @convention(c) (OpaquePointer, UnsafePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>, UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnAfcGetFileInfo = @convention(c) (OpaquePointer, UnsafePointer<CChar>, UnsafeMutableRawPointer) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnAfcFileInfoFree = @convention(c) (UnsafeMutableRawPointer) -> Void
    typealias FnAfcFileReadEntire = @convention(c) (OpaquePointer, UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnAfcFileReadDataFree = @convention(c) (UnsafeMutablePointer<UInt8>?, Int) -> Void
    typealias FnIdeviceOuterSliceFree = @convention(c) (UnsafeMutableRawPointer?, Int) -> Void
    typealias FnHouseArrestConnectRsd = @convention(c) (OpaquePointer, OpaquePointer, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnHouseArrestVend = @convention(c) (OpaquePointer, UnsafePointer<CChar>, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnHouseArrestFree = @convention(c) (OpaquePointer) -> Void

    // MARK: - Plist 符号
    typealias FnPlistNewDict = @convention(c) () -> plist_t?
    typealias FnPlistNewString = @convention(c) (UnsafePointer<CChar>) -> plist_t?
    typealias FnPlistDictSetItem = @convention(c) (plist_t, UnsafePointer<CChar>, plist_t) -> Void
    typealias FnPlistFree = @convention(c) (plist_t) -> Void

    // MARK: - SideInstaller 签名与账号符号
    typealias FnAppleSignin = @convention(c) (
        UnsafePointer<CChar>,                                                  // apple_id
        UnsafePointer<CChar>,                                                  // password
        UnsafePointer<CChar>,                                                  // anisette_url
        UnsafePointer<CChar>,                                                  // machine_name
        UnsafePointer<CChar>,                                                  // storage_dir
        Int32,                                                                 // remember_session
        (@convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<CChar>?, Int) -> Int32)?, // twofa_cb
        UnsafeMutableRawPointer?,                                              // ctx
        UnsafeMutablePointer<OpaquePointer?>?,                                 // out_session
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,                   // out_summary
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out_error
    ) -> Int32

    typealias FnSignIpa = @convention(c) (
        OpaquePointer,                                                         // session
        UnsafePointer<CChar>,                                                  // ipa_path
        UnsafePointer<CChar>?,                                                 // udid
        UnsafePointer<CChar>?,                                                 // device_name
        UnsafePointer<CChar>?,                                                 // pairing_file_path
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,                   // out_signed_path
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out_error
    ) -> Int32

    typealias FnSignSessionFree = @convention(c) (OpaquePointer) -> Void
    typealias FnStringFree = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    typealias FnForgetAppleSession = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32

    typealias FnAccountConfig = @convention(c) (
        OpaquePointer,                                                         // session
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,                   // out_json
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out_error
    ) -> Int32

    typealias FnLogInit = @convention(c) (
        (@convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void)?,
        UnsafeMutableRawPointer?
    ) -> Int32

    static let logInit: FnLogInit? = loadOptional("si_log_init")
    static let accountConfig: FnAccountConfig = load("si_account_config")
    static let connectRsd: FnConnectRsd = loadPreferIDevice("afc_client_connect_rsd")
    static let makeDirectory: FnMakeDirectory = loadPreferIDevice("afc_make_directory")
    static let fileOpen: FnFileOpen = loadPreferIDevice("afc_file_open")
    static let fileWrite: FnFileWrite = loadPreferIDevice("afc_file_write")
    static let fileClose: FnFileClose = loadPreferIDevice("afc_file_close")
    static let clientFree: FnClientFree = loadPreferIDevice("afc_client_free")
    static let afcListDirectory: FnAfcListDirectory? = loadIDevice("afc_list_directory")
    static let afcGetFileInfo: FnAfcGetFileInfo? = loadIDevice("afc_get_file_info")
    static let afcFileInfoFree: FnAfcFileInfoFree? = loadIDevice("afc_file_info_free")
    static let afcFileReadEntire: FnAfcFileReadEntire? = loadIDevice("afc_file_read_entire")
    static let afcFileReadDataFree: FnAfcFileReadDataFree? = loadIDevice("afc_file_read_data_free")
    static let ideviceOuterSliceFree: FnIdeviceOuterSliceFree? = loadIDevice("idevice_outer_slice_free")
    static let houseArrestConnectRsd: FnHouseArrestConnectRsd? = loadIDevice("house_arrest_client_connect_rsd")
    static let houseArrestVendContainer: FnHouseArrestVend? = loadIDevice("house_arrest_vend_container")
    static let houseArrestVendDocuments: FnHouseArrestVend? = loadIDevice("house_arrest_vend_documents")
    static let houseArrestFree: FnHouseArrestFree? = loadIDevice("house_arrest_client_free")
    typealias FnAdapterFree = @convention(c) (OpaquePointer) -> Void
    static let adapterFree: FnAdapterFree = loadPreferIDevice("adapter_free")

    static let plistNewDict: FnPlistNewDict = loadPreferIDevice("plist_new_dict")
    static let plistNewString: FnPlistNewString = loadPreferIDevice("plist_new_string")
    static let plistDictSetItem: FnPlistDictSetItem = loadPreferIDevice("plist_dict_set_item")
    static let plistFree: FnPlistFree = loadPreferIDevice("plist_free")

    typealias FnCertSignin = @convention(c) (
        UnsafePointer<CChar>,                                                  // apple_id
        UnsafePointer<CChar>,                                                  // password
        UnsafePointer<CChar>,                                                  // anisette_url
        UnsafePointer<CChar>,                                                  // machine_name
        UnsafePointer<CChar>,                                                  // storage_dir
        (@convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<CChar>?, Int) -> Int32)?, // twofa_cb
        UnsafeMutableRawPointer?,                                              // ctx
        UnsafeMutablePointer<OpaquePointer?>?,                                 // out_session
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,                   // out_summary
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out_error
    ) -> Int32
    
    typealias FnAppIdList = @convention(c) (
        OpaquePointer,                                                         // session
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,                   // out_json
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out_error
    ) -> Int32
    
    typealias FnCertSessionFree = @convention(c) (OpaquePointer) -> Void
    
    // MARK: - misagent 描述文件完整管理符号 (包含 Connect, Install, Remove, CopyAll)
    typealias FnMisagentConnect = @convention(c) (
        OpaquePointer,                                                         // provider (IdeviceProviderHandle)
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnMisagentInstall = @convention(c) (
        OpaquePointer,                                                         // client
        UnsafePointer<UInt8>?,                                                 // profile_data
        Int                                                                    // profile_len
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    
    typealias FnMisagentRemove = @convention(c) (
        OpaquePointer,                                                         // client
        UnsafePointer<CChar>?                                                  // profile_id (UUID)
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    
    typealias FnMisagentCopyAll = @convention(c) (
        OpaquePointer,                                                         // client
        UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?>?, // out_profiles
        UnsafeMutablePointer<UnsafeMutablePointer<Int>?>?,                     // out_profiles_len
        UnsafeMutablePointer<Int>?                                             // out_count
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    
    typealias FnMisagentFreeProfiles = @convention(c) (
        UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,                   // profiles
        UnsafeMutablePointer<Int>?,                                            // lens
        Int                                                                    // count
    ) -> Void
    typealias FnMisagentClientFree = @convention(c) (OpaquePointer) -> UnsafeMutablePointer<IdeviceFfiError>?
    static let misagentClientFree: FnMisagentClientFree = loadPreferIDevice("misagent_client_free")

    // MARK: - lockdownd heartbeat 符号 (CoreDeviceProxy 必需)
    // loopback VPN 过来的 lockdownd 连接会被系统当成网络 host，必须持续回答 Marco/Polo；
    // 否则 CoreDeviceProxy 完成 TLS 后会在 tunnel 请求上被直接挂断。
    typealias FnHeartbeatConnect = @convention(c) (
        OpaquePointer,                                                         // provider
        UnsafeMutablePointer<OpaquePointer?>?                                  // out client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnHeartbeatGetMarco = @convention(c) (
        OpaquePointer,                                                         // client
        UInt64,                                                                // interval
        UnsafeMutablePointer<UInt64>?                                          // out new interval
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnHeartbeatSendPolo = @convention(c) (
        OpaquePointer                                                          // client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnHeartbeatConnectRsd = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafeMutablePointer<OpaquePointer?>?                                  // out client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnHeartbeatClientFree = @convention(c) (OpaquePointer?) -> Void

    static let heartbeatConnect: FnHeartbeatConnect? = loadIDevice("heartbeat_connect")
    static let heartbeatConnectRsd: FnHeartbeatConnectRsd? = loadIDevice("heartbeat_connect_rsd")
    static let heartbeatGetMarco: FnHeartbeatGetMarco? = loadIDevice("heartbeat_get_marco")
    static let heartbeatSendPolo: FnHeartbeatSendPolo? = loadIDevice("heartbeat_send_polo")
    static let heartbeatClientFree: FnHeartbeatClientFree? = loadIDevice("heartbeat_client_free")

    // MARK: - installation_proxy 应用管理符号 (卸载与已安装应用检测)
    typealias FnInstallationProxyUninstall = @convention(c) (
        OpaquePointer,                                                         // client
        UnsafePointer<CChar>?,                                                 // bundle_id
        OpaquePointer?                                                         // options (nil)
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    
    typealias FnInstallationProxyGetApps = @convention(c) (
        OpaquePointer,                                                         // client
        UnsafePointer<CChar>?,                                                 // application_type (e.g. "User" or nil)
        UnsafePointer<UnsafePointer<CChar>?>?,                                 // bundle_identifiers
        Int,                                                                   // bundle_identifiers_len
        UnsafeMutablePointer<UnsafeMutablePointer<OpaquePointer?>?>?,          // out_result
        UnsafeMutablePointer<Int>?                                             // out_result_len
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnIdevicePlistArrayFree = @convention(c) (
        UnsafeMutablePointer<OpaquePointer?>?,                                 // plists
        Int                                                                    // len
    ) -> Void

    typealias FnPlistToXml = @convention(c) (
        OpaquePointer,                                                         // plist
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,                   // plist_xml
        UnsafeMutablePointer<UInt32>?                                          // length
    ) -> Int32

    typealias FnPlistToBin = @convention(c) (
        OpaquePointer,                                                         // plist
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,                   // plist_bin
        UnsafeMutablePointer<UInt32>?                                          // length
    ) -> Int32

    typealias FnPlistDictGetItem = @convention(c) (
        OpaquePointer,                                                         // plist dict
        UnsafePointer<CChar>                                                   // key
    ) -> OpaquePointer?

    typealias FnPlistGetStringVal = @convention(c) (
        OpaquePointer,                                                         // plist string node
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out string
    ) -> Void

    typealias FnPlistMemFree = @convention(c) (
        UnsafeMutableRawPointer?                                               // ptr
    ) -> Void

    // MARK: - lockdownd / image_mounter / cryptex 开发者镜像 (DDI) 挂载符号
    typealias FnLockdowndConnectRsd = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnLockdowndGetValue = @convention(c) (
        OpaquePointer,                                                         // client
        UnsafePointer<CChar>?,                                                 // key
        UnsafePointer<CChar>?,                                                 // domain
        UnsafeMutablePointer<plist_t?>?                                        // out_plist
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnLockdowndClientFree = @convention(c) (
        OpaquePointer?                                                         // client
    ) -> Void

    typealias FnPlistGetStringPtr = @convention(c) (
        plist_t?,                                                              // plist node
        UnsafeMutablePointer<UInt64>?                                          // out length
    ) -> UnsafePointer<CChar>?

    typealias FnPlistGetUintVal = @convention(c) (
        plist_t?,                                                              // plist integer node
        UnsafeMutablePointer<UInt64>?                                          // out value
    ) -> Void

    typealias FnImageMounterConnectRsd = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnImageMounterFree = @convention(c) (
        OpaquePointer?                                                         // client
    ) -> Void

    typealias FnImageMounterCopyDevices = @convention(c) (
        OpaquePointer,                                                         // client
        UnsafeMutablePointer<UnsafeMutablePointer<plist_t?>?>?,                // out_devices
        UnsafeMutablePointer<Int>?                                             // out_count
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnImageMounterMountPersonalizedRsd = @convention(c) (
        OpaquePointer,                                                         // client
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafePointer<UInt8>?,                                                 // image
        Int,                                                                   // image_len
        UnsafePointer<UInt8>?,                                                 // trust_cache
        Int,                                                                   // trust_cache_len
        UnsafePointer<UInt8>?,                                                 // build_manifest
        Int,                                                                   // build_manifest_len
        UnsafeRawPointer?,                                                     // info_plist
        UInt64                                                                 // unique_chip_id
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnCryptex1AssetsLoad = @convention(c) (
        UnsafePointer<CChar>,                                                  // restore_dir
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_handle
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnCryptex1AssetsFree = @convention(c) (
        OpaquePointer?                                                         // handle
    ) -> Void

    typealias FnCryptexdInstalledDdi = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_installed
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnCryptexdInstallDdi = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        OpaquePointer,                                                         // assets
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_installed
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnCryptexdFreeInstalledCryptex = @convention(c) (
        OpaquePointer?                                                         // installed
    ) -> Void

    // MARK: - debug_proxy 调试与 JIT 挂载符号
    typealias FnDebugProxyConnectRsd = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_proxy
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    
    typealias FnDebugProxyFree = @convention(c) (OpaquePointer) -> Void
    
    typealias FnDebugserverCommandNew = @convention(c) (
        UnsafePointer<CChar>?,                                                 // command (e.g. "vAttach;%d")
        UnsafePointer<UnsafePointer<CChar>?>?,                                 // argv
        Int                                                                    // argc
    ) -> OpaquePointer?
    
    typealias FnDebugserverCommandFree = @convention(c) (OpaquePointer) -> Void
    
    typealias FnDebugProxySendCommand = @convention(c) (
        OpaquePointer,                                                         // proxy
        OpaquePointer,                                                         // command
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out_response
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnDebugProxyReadResponse = @convention(c) (
        OpaquePointer,                                                         // proxy
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out_response
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnDebugProxyRead = @convention(c) (
        OpaquePointer,                                                         // proxy
        UInt,                                                                  // len
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out_response
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnDebugProxySendRaw = @convention(c) (
        OpaquePointer,                                                         // proxy
        UnsafePointer<UInt8>?,                                                 // data
        Int                                                                    // len
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnDebugProxySendAck = @convention(c) (
        OpaquePointer                                                          // proxy
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnDebugProxySetAckMode = @convention(c) (
        OpaquePointer,                                                         // proxy
        Int32                                                                  // enabled
    ) -> Void

    static let appleSignin: FnAppleSignin = load("si_apple_signin")
    static let certSignin: FnCertSignin = load("si_cert_signin")
    static let appIdList: FnAppIdList = load("si_appid_list")
    static let certSessionFree: FnCertSessionFree = load("si_cert_session_free")
    static let signIpa: FnSignIpa = load("si_sign_ipa")
    static let signSessionFree: FnSignSessionFree = load("si_sign_session_free")
    static let stringFree: FnStringFree = load("si_string_free")
    static let forgetAppleSession: FnForgetAppleSession = load("si_forget_apple_session")
    
    static let misagentConnect: FnMisagentConnect? = loadIDevice("misagent_connect")
    static let afcClientConnect: FnMisagentConnect? = loadIDevice("afc_client_connect")
    static let installationProxyConnect: FnMisagentConnect? = loadIDevice("installation_proxy_connect")
    static let misagentInstall: FnMisagentInstall? = loadIDevice("misagent_install")
    static let misagentRemove: FnMisagentRemove? = loadIDevice("misagent_remove")
    static let misagentCopyAll: FnMisagentCopyAll = loadPreferIDevice("misagent_copy_all")
    static let misagentFreeProfiles: FnMisagentFreeProfiles = loadPreferIDevice("misagent_free_profiles")
    
    static let installationProxyUninstall: FnInstallationProxyUninstall? = loadIDevice("installation_proxy_uninstall")
    static let installationProxyGetApps: FnInstallationProxyGetApps = loadPreferIDevice("installation_proxy_get_apps")
    static let idevicePlistArrayFree: FnIdevicePlistArrayFree? = loadIDevice("idevice_plist_array_free")
    static let plistToXml: FnPlistToXml? = loadIDevice("plist_to_xml")
    static let plistToBin: FnPlistToBin = loadPreferIDevice("plist_to_bin")
    static let plistDictGetItem: FnPlistDictGetItem = loadPreferIDevice("plist_dict_get_item")
    static let plistGetStringVal: FnPlistGetStringVal = loadPreferIDevice("plist_get_string_val")
    static let plistMemFree: FnPlistMemFree = loadPreferIDevice("plist_mem_free")

    // MARK: - 开发者镜像 (DDI) 挂载符号（iOS 17.4+ RSD / Cryptex）
    static let lockdowndConnectRsd: FnLockdowndConnectRsd? = loadOptionalFromIDevice("lockdownd_connect_rsd")
    static let lockdowndGetValue: FnLockdowndGetValue? = loadOptionalFromIDevice("lockdownd_get_value")
    static let lockdowndClientFree: FnLockdowndClientFree? = loadOptionalFromIDevice("lockdownd_client_free")
    static let plistGetStringPtr: FnPlistGetStringPtr? = loadOptionalFromIDevice("plist_get_string_ptr")
    static let plistGetUintVal: FnPlistGetUintVal? = loadOptionalFromIDevice("plist_get_uint_val")

    static let imageMounterConnectRsd: FnImageMounterConnectRsd? = loadOptionalFromIDevice("image_mounter_connect_rsd")
    static let imageMounterFree: FnImageMounterFree? = loadOptionalFromIDevice("image_mounter_free")
    static let imageMounterCopyDevices: FnImageMounterCopyDevices? = loadOptionalFromIDevice("image_mounter_copy_devices")
    static let imageMounterMountPersonalizedRsd: FnImageMounterMountPersonalizedRsd? = loadOptionalFromIDevice("image_mounter_mount_personalized_rsd")

    static let cryptex1AssetsLoad: FnCryptex1AssetsLoad? = loadOptionalFromIDevice("cryptex1_assets_load")
    static let cryptex1AssetsFree: FnCryptex1AssetsFree? = loadOptionalFromIDevice("cryptex1_assets_free")
    static let cryptexdInstalledDdi: FnCryptexdInstalledDdi? = loadOptionalFromIDevice("cryptexd_installed_ddi")
    static let cryptexdInstallDdi: FnCryptexdInstallDdi? = loadOptionalFromIDevice("cryptexd_install_ddi")
    static let cryptexdFreeInstalledCryptex: FnCryptexdFreeInstalledCryptex? = loadOptionalFromIDevice("cryptexd_free_installed_cryptex")

    // MARK: - RemotePairing / RSD / Tunnel 动态加载符号 (彻底杜绝静态链接依赖)
    typealias FnRpPairingFileRead = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnTunnelCreateRppairing = @convention(c) (
        UnsafePointer<sockaddr>?,
        socklen_t,
        UnsafePointer<CChar>?,
        OpaquePointer?,
        (@convention(c) (UnsafeMutableRawPointer?) -> UnsafePointer<CChar>?)?,
        UnsafeMutableRawPointer?,
        UnsafeMutablePointer<OpaquePointer?>?,
        UnsafeMutablePointer<OpaquePointer?>?
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnTunnelCreateRppairingMultihost = @convention(c) (
        UnsafePointer<sockaddr>?,
        socklen_t,
        UnsafePointer<CChar>?,
        OpaquePointer?,
        (@convention(c) (UnsafeMutableRawPointer?) -> UnsafePointer<CChar>?)?,
        UnsafeMutableRawPointer?,
        UnsafePointer<UnsafePointer<CChar>?>?,
        UInt,
        UnsafeMutablePointer<TunnelFailureKind>?,
        UnsafeMutablePointer<OpaquePointer?>?,
        UnsafeMutablePointer<OpaquePointer?>?
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnTunnelCreateUsb = @convention(c) (
        OpaquePointer,
        UnsafeMutablePointer<OpaquePointer?>?,
        UnsafeMutablePointer<OpaquePointer?>?
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnRsdHandshakeFree = @convention(c) (OpaquePointer) -> Void
    typealias FnMisagentConnectRsd = @convention(c) (
        OpaquePointer,
        OpaquePointer,
        UnsafeMutablePointer<OpaquePointer?>?
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnInstallationProxyConnectRsd = @convention(c) (
        OpaquePointer,
        OpaquePointer,
        UnsafeMutablePointer<OpaquePointer?>?
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnInstallationProxyClientFree = @convention(c) (OpaquePointer) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnInstallationProxyInstallWithCallback = @convention(c) (
        OpaquePointer,
        UnsafePointer<CChar>,
        OpaquePointer?,
        (@convention(c) (UInt64, UnsafeMutableRawPointer?) -> Void)?,
        UnsafeMutableRawPointer?
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    static let rpPairingFileRead: FnRpPairingFileRead = loadPreferIDevice("rp_pairing_file_read")
    
    // MARK: - Lockdown 配对与 Provider
    typealias FnIdevicePairingFileRead = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnIdevicePairingFileFree = @convention(c) (OpaquePointer) -> Void
    typealias FnIdeviceTcpProviderNew = @convention(c) (UnsafePointer<sockaddr>?, OpaquePointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnIdeviceProviderFree = @convention(c) (OpaquePointer) -> Void

    static let idevicePairingFileRead: FnIdevicePairingFileRead = loadPreferIDevice("idevice_pairing_file_read")
    static let idevicePairingFileFree: FnIdevicePairingFileFree = loadPreferIDevice("idevice_pairing_file_free")
    static let ideviceTcpProviderNew: FnIdeviceTcpProviderNew = loadPreferIDevice("idevice_tcp_provider_new")
    static let ideviceProviderFree: FnIdeviceProviderFree = loadPreferIDevice("idevice_provider_free")
    static let tunnelCreateRppairing: FnTunnelCreateRppairing? = loadIDevice("tunnel_create_rppairing")
    static let tunnelCreateRppairingMultihost: FnTunnelCreateRppairingMultihost? = loadIDevice("tunnel_create_rppairing_multihost")
    static let tunnelCreateUsb: FnTunnelCreateUsb = loadPreferIDevice("tunnel_create_usb")
    static let rsdHandshakeFree: FnRsdHandshakeFree = loadPreferIDevice("rsd_handshake_free")
    static let misagentConnectRsd: FnMisagentConnectRsd = loadPreferIDevice("misagent_connect_rsd")
    static let installationProxyConnectRsd: FnInstallationProxyConnectRsd = loadPreferIDevice("installation_proxy_connect_rsd")
    static let installationProxyClientFree: FnInstallationProxyClientFree = loadPreferIDevice("installation_proxy_client_free")
    static let installationProxyInstallWithCallback: FnInstallationProxyInstallWithCallback = loadPreferIDevice("installation_proxy_install_with_callback")

    static let debugProxyConnectRsd: FnDebugProxyConnectRsd? = loadIDevice("debug_proxy_connect_rsd")
    static let debugProxyFree: FnDebugProxyFree? = loadIDevice("debug_proxy_free")
    static let debugserverCommandNew: FnDebugserverCommandNew? = loadIDevice("debugserver_command_new")
    static let debugserverCommandFree: FnDebugserverCommandFree? = loadIDevice("debugserver_command_free")
    static let debugProxySendCommand: FnDebugProxySendCommand? = loadIDevice("debug_proxy_send_command")
    static let debugProxyReadResponse: FnDebugProxyReadResponse? = loadIDevice("debug_proxy_read_response")
    static let debugProxyRead: FnDebugProxyRead? = loadIDevice("debug_proxy_read")
    static let debugProxySendRaw: FnDebugProxySendRaw? = loadIDevice("debug_proxy_send_raw")
    static let debugProxySendAck: FnDebugProxySendAck? = loadIDevice("debug_proxy_send_ack")
    static let debugProxySetAckMode: FnDebugProxySetAckMode? = loadIDevice("debug_proxy_set_ack_mode")

    // MARK: - RemotePairing 免电脑端内配对符号
    typealias FnPairingRunHost = @convention(c) (
        UnsafePointer<CChar>?,                                                  // bind_addr
        UInt16,                                                                // port
        UnsafePointer<CChar>?,                                                  // name
        UnsafePointer<CChar>?,                                                  // model
        UnsafePointer<CChar>?,                                                  // out_path
        UnsafePointer<CChar>?,                                                  // host_alt_irk_hex
        UnsafePointer<CChar>?,                                                  // host_identifier
        SIPairReadyCb?,                                                        // ready_cb
        SIPairPinCb?,                                                          // pin_cb
        UnsafeMutableRawPointer?,                                              // ctx
        UnsafeMutablePointer<SIPairResult>?                                    // out
    ) -> Int32

    typealias FnPairingResultFree = @convention(c) (UnsafeMutablePointer<SIPairResult>?) -> Void

    static let pairingRunHost: FnPairingRunHost? = loadOptional("si_pairing_run_host")
    static let pairingResultFree: FnPairingResultFree? = loadOptional("si_pairing_result_free")

    // MARK: - 开源 IDevice.framework 端内 RemotePairing Host 符号（纯 MIT 开源，全 iOS 16~27 可用）
    typealias FnPairableHostPrepare = @convention(c) (
        UnsafePointer<CChar>,                                                  // name
        UnsafePointer<CChar>?,                                                 // model
        Bool,                                                                  // allows_pinless_pairing
        UnsafeMutablePointer<OpaquePointer?>,                                  // out_handle
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,                    // out_service_id
        UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,                    // out_txt_data
        UnsafeMutablePointer<UInt>,                                            // out_txt_len
        UnsafeMutablePointer<UInt8>?                                           // out_host_alt_irk (16 bytes, optional)
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnPairableHostAcceptFd = @convention(c) (
        OpaquePointer,                                                         // handle
        Int32,                                                                 // fd
        IDevicePairableHostPinCb?,                                             // pin_cb
        UnsafeMutableRawPointer?,                                              // ctx
        UnsafeMutablePointer<UnsafeMutablePointer<RpPairingPeerDeviceC>?>?,    // out_peer_device
        UnsafeMutablePointer<OpaquePointer?>                                   // out_pairing_file
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnPairableHostFree = @convention(c) (OpaquePointer?) -> Void
    typealias FnRpPairingFileWrite = @convention(c) (OpaquePointer, UnsafePointer<CChar>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnRpPairingFileFree = @convention(c) (OpaquePointer?) -> Void
    typealias FnRpPairingPeerDeviceFree = @convention(c) (UnsafeMutablePointer<RpPairingPeerDeviceC>?) -> Void
    typealias FnIDeviceStringFree = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    typealias FnIDeviceDataFree = @convention(c) (UnsafeMutablePointer<UInt8>?, UInt) -> Void
    typealias FnIDeviceErrorFree = @convention(c) (UnsafeMutablePointer<IdeviceFfiError>?) -> Void

    static let pairableHostPrepare: FnPairableHostPrepare? = loadOptionalFromIDevice("pairable_host_prepare")
    static let pairableHostAcceptFd: FnPairableHostAcceptFd? = loadOptionalFromIDevice("pairable_host_accept_fd")
    static let pairableHostFree: FnPairableHostFree? = loadOptionalFromIDevice("pairable_host_free")
    static let rpPairingFileWrite: FnRpPairingFileWrite? = loadOptionalFromIDevice("rp_pairing_file_write")
    static let rpPairingFileFree: FnRpPairingFileFree? = loadOptionalFromIDevice("rp_pairing_file_free")
    static let rpPairingPeerDeviceFree: FnRpPairingPeerDeviceFree? = loadOptionalFromIDevice("rppairing_peer_device_free")
    static let ideviceStringFree: FnIDeviceStringFree? = loadOptionalFromIDevice("idevice_string_free")
    static let ideviceDataFree: FnIDeviceDataFree? = loadOptionalFromIDevice("idevice_data_free")
    static let ideviceErrorFree: FnIDeviceErrorFree? = loadOptionalFromIDevice("idevice_error_free")

    static var isIDevicePairingAvailable: Bool {
        pairableHostPrepare != nil && pairableHostAcceptFd != nil && rpPairingFileWrite != nil
    }

    /// 已彻底移除闭源 SideInstallerFFI.framework，所有签名走官方 AltSign+ZSign，端内配对与设备通信全部走纯开源 IDevice.framework
    static var isSideInstallerFFISafeToLoad: Bool { false }
    static var isSideInstallerFFIAvailable: Bool { false }

    private static let dylibHandle: UnsafeMutableRawPointer? = nil
    
    private static let ideviceDylibHandle: UnsafeMutableRawPointer? = {
        // 严格按职责双库隔离（杜绝任何跨 dylib 混用 Rust FFI 句柄）：
        // - IDevice.framework：100% 独占所有设备通信/隧道/RSD/AFC/installation_proxy/misagent/debug_proxy/plist 符号
        //   （全 iOS 16~27 通用，且完整导出 misagent_install / misagent_remove / installation_proxy_uninstall / debug_proxy_*）；
        // - SideInstallerFFI.framework：仅负责 si_* 签名与端内配对符号（不导出 misagent_install）。
        let bundlePath = Bundle.main.bundleURL.appendingPathComponent("Frameworks/IDevice.framework/IDevice").path
        if let h = dlopen(bundlePath, RTLD_LAZY | RTLD_LOCAL) {
            NSLog("[SideFFI] ✅ 成功从 App Bundle 加载 IDevice: %@", bundlePath)
            return h
        }
        // App Extension（如 LiveProcess.appex）的 Bundle.main 位于 PlugIns/LiveProcess.appex，需要回溯两级至宿主 Frameworks/
        let parentFrameworksPath = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Frameworks/IDevice.framework/IDevice").path
        if let h = dlopen(parentFrameworksPath, RTLD_LAZY | RTLD_LOCAL) {
            NSLog("[SideFFI] ✅ 成功从宿主 Bundle Frameworks 加载 IDevice: %@", parentFrameworksPath)
            return h
        }
        if let h = dlopen("@rpath/IDevice.framework/IDevice", RTLD_LAZY | RTLD_LOCAL) {
            NSLog("[SideFFI] ✅ 成功从 @rpath 加载 IDevice")
            return h
        }
        let errStr = dlerror().flatMap { String(cString: $0) } ?? "未知错误"
        NSLog("[SideFFI] ⚠️ IDevice.framework dlopen 未命中: %@", errStr)
        return nil
    }()

    static func loadOptional<T>(_ symbol: String) -> T? {
        if let handle = ideviceDylibHandle, let sym = dlsym(handle, symbol) {
            return unsafeBitCast(sym, to: T.self)
        }
        return nil
    }

    static func loadOptionalFromIDevice<T>(_ symbol: String) -> T? {
        if let handle = ideviceDylibHandle, let sym = dlsym(handle, symbol) {
            return unsafeBitCast(sym, to: T.self)
        }
        return nil
    }

    private static func loadPreferIDevice<T>(_ symbol: String) -> T {
        // 所有设备/隧道/RSD/misagent/AFC/installation_proxy/plist 符号统一优先从 IDevice.framework 解析，
        // 确保 RpPairingFile / Adapter / RsdHandshake / MisagentClient / AfcClient 100% 同源、零跨库混用！
        if let handle = ideviceDylibHandle, let sym = dlsym(handle, symbol) {
            return unsafeBitCast(sym, to: T.self)
        }
        if let handle = dylibHandle, let sym = dlsym(handle, symbol) {
            return unsafeBitCast(sym, to: T.self)
        }
        NSLog("[SideFFI] ⚠️ 符号加载降级: 未能在 IDevice 或 SideInstallerFFI 中找到符号 %@", symbol)
        let dummyPtr = UnsafeMutableRawPointer(bitPattern: 0x1)!
        return unsafeBitCast(dummyPtr, to: T.self)
    }

    private static func load<T>(_ symbol: String) -> T {
        if let handle = dylibHandle, let sym = dlsym(handle, symbol) {
            return unsafeBitCast(sym, to: T.self)
        }
        if let handle = ideviceDylibHandle, let sym = dlsym(handle, symbol) {
            return unsafeBitCast(sym, to: T.self)
        }
        NSLog("[SideFFI] ⚠️ 符号加载降级: 未能在 SideInstallerFFI 或 IDevice 中找到符号 %@", symbol)
        // 创建一个安全空指针以防启动崩溃
        let dummyPtr = UnsafeMutableRawPointer(bitPattern: 0x1)!
        return unsafeBitCast(dummyPtr, to: T.self)
    }
    
    private static func loadIDevice<T>(_ symbol: String) -> T? {
        if let handle = ideviceDylibHandle {
            if let sym = dlsym(handle, symbol) {
                return unsafeBitCast(sym, to: T.self)
            }
            // IDevice.framework 已加载时严禁回退到 SideInstallerFFI，防止跨库句柄混用（如 tunnel_create_rppairing_multihost）
            return nil
        }
        if let handle = dylibHandle, let sym = dlsym(handle, symbol) {
            return unsafeBitCast(sym, to: T.self)
        }
        return nil
    }
}
