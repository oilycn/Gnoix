//
//  ContainerDefaultsKeys.swift
//  Gnoix
//
//  容器 / 多任务模块使用的 UserDefaults 键名集中管理。
//  这些字符串同时被 ObjC（main.m、LCMultitaskSceneViewController.m）与官方 LiveContainer 内核读取，
//  所以值必须保持不变，这里只做 Swift 侧的引用收敛，避免手写字符串拼错。
//

import Foundation

enum UDKey {

    enum Container {
        // 免 JIT 证书与启动握手（ObjC 侧同名字符串读取）
        static let certificatePassword = "LCCertificatePassword"
        static let certificateData = "LCCertificateData"
        static let certificateTeamID = "LCCertificateTeamID"
        // 上一张证书的备份槽（证书专题第 2 步）：删证/覆写主存储前由 backupCurrentCertificateToPrevSlot 转存，只进不出
        static let certificateDataPrev = "LCCertificateData.prev"
        static let certificatePasswordPrev = "LCCertificatePassword.prev"
        static let ignoreJITOnLaunch = "LCIgnoreJITOnLaunch"

        // 客态启动请求
        static let selected = "selected"
        static let selectedContainer = "selectedContainer"
        static let lastLaunchDataUUID = "lastLaunchDataUUID"
        static let launchRequestID = "GnoixContainerLaunchRequestID"
        static let launchRequestTime = "GnoixContainerLaunchRequestTime"
        static let needInternalJIT = "GnoixNeedInternalJIT"
        static let autoTriggerStikDebug = "GnoixAutoTriggerStikDebugAfterLaunch"
        static let pendingGuestOpenURL = "GnoixPendingGuestOpenURL"

        // 插件
        static let sharedTweaks = "GnoixSharedTweaks"
        static let tweakFolder = "LCTweakFolder"

        // 状态与错误
        static let lastReportedError = "lastReportedContainerError"
        static let launchError = "error"
        static let keepSelectedWhenQuit = "LCKeepSelectedWhenQuit"
        static let pendingCodeSignInvalidation = "GnoixContainer_PendingCodeSignInvalidation"
        static let hostResignPendingRestart = "Gnoix_HostResignCompletedPendingRestart"
    }
}
