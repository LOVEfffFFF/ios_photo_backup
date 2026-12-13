import UIKit
import Flutter
import AVFoundation
import Photos
import UniformTypeIdentifiers
import Network
import ObjectiveC
import CryptoKit
import ImageIO

// MARK: - 崩溃捕获的底层工具（顶层函数）
//
// 这些必须是顶层函数：signal() 要求 @convention(c) 函数指针，只有全局函数能传。
// 全部基于 stdio（fopen/fwrite/fputs/fclose 都属于 async-signal-safe），
// 因此在信号处理上下文里调用是安全的 —— 崩溃现场最忌讳的就是再崩溃一次。

/// 信号处理器写日志的路径。信号上下文里不能调 Objective-C API（可能死锁），
/// 所以在安装阶段就把路径备好。
private var g_signalLogPath: UnsafeMutablePointer<CChar>?

/// 安装前的系统异常处理器，崩溃记录完要交回给它
private var g_prevExceptionHandler: (@convention(c) (NSException) -> Void)?

/// 用 C stdio 追加写入文本。不用 Swift 的 File/Foundation 是为了 signal 安全。
private func appendCrashText(_ text: String, toPath path: String) {
    text.withCString { cstr in
        if let fp = fopen(path, "a") {
            fputs(cstr, fp)
            fclose(fp)
        }
    }
}

/// 同上，直接写字节（用于避免不必要的字符串拷贝）
private func appendCrashText(_ bytes: UnsafeRawPointer, length: Int, toPath path: String) {
    if let fp = fopen(path, "ab") {
        if length > 0 {
            _ = fwrite(bytes, 1, length, fp)
        }
        fclose(fp)
    }
}

/// 信号名（不用 strsignal：它未必是 async-signal-safe）
private let kSignalNames: [Int32: String] = [
    SIGSEGV: "SIGSEGV 非法内存访问", SIGABRT: "SIGABRT abort/断言失败",
    SIGBUS: "SIGBUS 总线错误", SIGILL: "SIGILL 非法指令",
    SIGFPE: "SIGFPE 算术错误", SIGTRAP: "SIGTRAP 陷阱（如强制解包 nil）",
]

/// POSIX 信号处理器：覆盖 Swift 运行时的内存错误（ObjC 异常处理器拦不住这些）
private func photoBackupSignalHandler(_ sig: Int32) {
    if let path = g_signalLogPath, let fp = fopen(path, "a") {
        var now = time(nil)
        var tbuf = [CChar](repeating: 0, count: 32)
        strftime(&tbuf, tbuf.count, "%Y-%m-%d %H:%M:%S", localtime(&now))
        let name = kSignalNames[sig] ?? "未知信号"
        // 用 fputs 而非 fprintf：fprintf 是变参（variadic）函数，Swift 不可用
        fputs("\n===== 信号崩溃 =====\n", fp)
        fputs("[\(String(cString: tbuf))] signal=\(sig) (\(name))\n", fp)

        // 回溯调用栈。这里只打印地址，不做符号解析 —— backtrace 是
        // async-signal-safe 的，而 dladdr/backtrace_symbols 涉及动态链接器，不安全。
        // 地址本身已经足够定位到崩溃点：配合下面的「崩溃前操作日志」看上下文即可。
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 48)
        let n = backtrace(&frames, Int32(frames.count))
        for i in 0..<Int(n) {
            if let f = frames[i] {
                fputs("    frame \(i)  addr=0x\(String(UInt(bitPattern: f), radix: 16))\n", fp)
            }
        }
        fputs("（上面是内存地址而非符号名；结合崩溃前的操作日志定位）\n", fp)
        fclose(fp)
    }
    // 交回默认行为，让系统照常记录这次崩溃
    signal(sig, SIG_DFL)
    raise(sig)
}

@UIApplicationMain
@objc class AppDelegate: FlutterAppDelegate {

    private var photoChannel: FlutterMethodChannel?
    private var scannerChannel: FlutterMethodChannel?

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // 保持屏幕常亮，防止锁屏中断大批量操作
        application.isIdleTimerDisabled = true

        GeneratedPluginRegistrant.register(with: self)

        // 最先装崩溃捕获器：后面任何一步崩掉都要能留下记录
        installCrashCapture()

        // 注册原生照片桥接插件
        if let controller = window?.rootViewController as? FlutterViewController {
            let messenger = controller.binaryMessenger
            photoChannel = FlutterMethodChannel(
                name: "com.photobackup/photo_library",
                binaryMessenger: messenger
            )
            photoChannel?.setMethodCallHandler(handlePhotoCall)

            // 注册扫码桥（配对二维码）。扫到的字符串**原样**回传，
            // pb1|地址|令牌 的解析放在 Dart 侧 —— 格式以后要改（加字段、
            // 换版本号）不用重新出包测原生部分。
            scannerChannel = FlutterMethodChannel(
                name: "com.photobackup/scanner",
                binaryMessenger: messenger
            )
            scannerChannel?.setMethodCallHandler(handleScannerCall)
        }

        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    /// 正常退出（用户手动关闭 / 被系统终止）时清掉启动标记。
    /// 被 iOS 后台直接回收时不会走到这里 —— 标记会残留，下次启动据此提示「疑似异常退出」。
    override func applicationWillTerminate(_ application: UIApplication) {
        clearRunMarker()
        super.applicationWillTerminate(application)
    }

    // MARK: - 崩溃捕获与日志落盘
    //
    // 崩溃时进程直接死掉，任何「崩溃后再上传」的方案都不可行。真正靠得住的做法是
    // **崩溃现场把信息写进沙盒文件，下次启动再上报**。分三层覆盖：
    //
    //  ① Objective-C 异常（NSSetUncaughtExceptionHandler）
    //     例如 KVC 读未定义 key 抛的 NSUnknownKeyException。这类异常能拿到完整的
    //     callStackSymbols，是排查崩溃最有价值的信息。
    //
    //  ② POSIX 信号（Swift 运行时的内存错误）
    //     数组越界、强制解包 nil、栈溢出等，ObjC 异常处理器拦不住，只能靠信号兜底。
    //     信号上下文里只调 async-signal-safe 函数，因此只写最小必要信息。
    //
    //  ③ 异常退出标记
    //     前两层都没触发但进程没了时兜底。诚实说明：iOS 后台回收**不会**调用
    //     applicationWillTerminate，会留下标记，所以这一条标为「疑似」而非确证。

    /// 日志目录：Documents/logs（Dart 侧也写同一目录，便于统一上报）
    static func logsDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("logs", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// 时间戳：文件名与日志行都用它，保证同一份日志里的时间可排序
    static func stamp(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: date)
    }

    /// 追加一行运行日志（与 Dart 侧写入同一批文件）
    @discardableResult
    static func appendLogLine(_ line: String) {
        let path = logsDirectory().appendingPathComponent("app.log").path
        let text = line.hasSuffix("\n") ? line : line + "\n"
        if let data = text.data(using: .utf8) {
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                if let base = raw.baseAddress {
                    appendCrashText(base, length: raw.count, toPath: path)
                }
            }
        }
    }

    /// 列出日志文件（崩溃日志优先），供 Dart 侧展示与上报
    static func listLogs() -> [[String: Any]] {
        let dir = logsDirectory()
        var items: [[String: Any]] = []
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return items }
        for f in files where f.pathExtension == "log" {
            let attrs = try? FileManager.default.attributesOfItem(atPath: f.path)
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            let modified = (attrs?[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0)
            items.append([
                "name": f.lastPathComponent,
                "size": size,
                "modified": modified.timeIntervalSince1970,
                "isCrash": f.lastPathComponent.hasPrefix("crash"),
            ])
        }
        // 崩溃日志排前面，其余按修改时间倒序。
        // 用 as? 而不是 as!：字典是 [String: Any]，强转失败会崩 ——
        // 而这个方法正是崩溃后要调用的，绝不能自己再崩一次。
        return items.sorted { a, b in
            let ac = (a["isCrash"] as? Bool) ?? false
            let bc = (b["isCrash"] as? Bool) ?? false
            if ac != bc {
                return ac
            }
            let am = (a["modified"] as? Double) ?? 0
            let bm = (b["modified"] as? Double) ?? 0
            return am > bm
        }
    }

    /// 读取某个日志文件的全部内容
    static func readLog(_ name: String) -> String? {
        // 防目录穿越：只允许纯文件名，不接受任何分隔符
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"),
              name.hasSuffix(".log") else { return nil }
        let path = logsDirectory().appendingPathComponent(name).path
        return try? String(contentsOfFile: path, encoding: .utf8)
    }

    /// 启动时检查上次运行是否异常结束，并安装崩溃捕获器
    func installCrashCapture() {
        // ③ 异常退出标记：残留即说明上次没走到正常终止
        let marker = Self.logsDirectory().appendingPathComponent("running.marker")
        let fm = FileManager.default
        if fm.fileExists(atPath: marker.path),
           let attrs = try? fm.attributesOfItem(atPath: marker.path),
           let created = attrs[.creationDate] as? Date {
            Self.appendLogLine(
                "[warn] 上次运行的启动标记仍然存在（标记于 \(Self.stamp(created))）→ "
                + "上次未走到正常终止。可能是崩溃，也可能是被 iOS 后台回收"
                + "（iOS 回收进程不调用 applicationWillTerminate），因此不作崩溃确证。")
        }
        try? "started \(Self.stamp())".write(to: marker, atomically: true, encoding: .utf8)

        // ① Objective-C 异常
        g_prevExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            var text = "\n===== Objective-C 崩溃 =====\n"
            text += "时间: \(AppDelegate.stamp())\n"
            text += "name: \(exception.name.rawValue)\n"
            text += "reason: \(exception.reason ?? "无")\n"
            text += "userInfo: \(exception.userInfo)\n"
            text += "callStack:\n"
            for s in exception.callStackSymbols {
                text += "  \(s)\n"
            }
            let path = AppDelegate.logsDirectory()
                .appendingPathComponent("crash-objc-\(AppDelegate.stamp()).log").path
            appendCrashText(text, toPath: path)
            AppDelegate.appendLogLine("[fatal] Objective-C 崩溃: \(exception.name.rawValue) / \(exception.reason ?? "无")")

            // 交回原处理器（通常是系统的崩溃报告器），否则退回 abort
            if let prev = g_prevExceptionHandler {
                prev(exception)
            } else {
                abort()
            }
        }

        // ② POSIX 信号：Swift 运行时的内存错误走这里
        let crashPath = Self.logsDirectory().appendingPathComponent("crash-signal.log").path
        g_signalLogPath = strdup(crashPath)
        for sig in [SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGFPE, SIGTRAP] {
            signal(sig, photoBackupSignalHandler)
        }

        Self.appendLogLine("[info] 崩溃捕获器已安装（NSException + 信号 + 异常退出标记）")
    }

    /// 正常退出时清掉启动标记（被系统回收时不会走到这里）
    func clearRunMarker() {
        let marker = Self.logsDirectory().appendingPathComponent("running.marker")
        try? FileManager.default.removeItem(at: marker)
    }

    // MARK: - Method Channel Handler

    private func handlePhotoCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "fetchAllAssets":
            fetchAllAssets(result: result)
        case "exportPhotoAsset":
            exportPhotoAsset(call: call, result: result)
        case "exportVideoAsset":
            exportVideoAsset(call: call, result: result)
        case "exportLivePhotoVideo":
            exportLivePhotoVideo(call: call, result: result)
        case "savePhotoToLibrary":
            savePhotoToLibrary(call: call, result: result)
        case "saveVideoToLibrary":
            saveVideoToLibrary(call: call, result: result)
        case "saveLivePhotoToLibrary":
            saveLivePhotoToLibrary(call: call, result: result)
        case "requestLocalNetworkPermission":
            requestLocalNetworkPermission(result: result)
        case "checkAssetsExist":
            checkAssetsExist(call: call, result: result)
        case "getAssetDetail":
            getAssetDetail(call: call, result: result)
        case "hashAssetResources":
            hashAssetResources(call: call, result: result)
        case "analyzeAssetEditing":
            analyzeAssetEditing(call: call, result: result)
        case "scanUsedEffects":
            scanUsedEffects(call: call, result: result)
        case "addAssetsToAlbums":
            addAssetsToAlbums(call: call, result: result)
        case "getAssetFullInfo":
            getAssetFullInfo(call: call, result: result)
        case "getAssetState":
            getAssetState(call: call, result: result)
        case "getAssetThumbnails":
            getAssetThumbnails(call: call, result: result)
        case "probeAdjustmentVariants":
            probeAdjustmentVariants(call: call, result: result)
        case "deleteAssets":
            deleteAssets(call: call, result: result)
        case "savePhotoWithExtras":
            savePhotoWithExtras(call: call, result: result)
        case "listLogs":
            DispatchQueue.global().async { result(AppDelegate.listLogs()) }
        case "readLog":
            let args = call.arguments as? [String: Any]
            let name = args?["name"] as? String ?? ""
            result(AppDelegate.readLog(name))
        case "appendLog":
            let args = call.arguments as? [String: Any]
            let line = args?["line"] as? String ?? ""
            if !line.isEmpty {
                AppDelegate.appendLogLine(line)
                result(true)
            } else {
                result(false)
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - 扫码配置（配对二维码）

    /// 弹出原生扫码界面，扫到的字符串原样回传（nil = 用户取消）
    private func handleScannerCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "scanQrCode":
            // 权限先问清楚。被拒绝时若直接弹相机界面，用户看到的是一个
            // 关不掉的空屏，完全不知道去哪恢复 —— 不如把原因说明白。
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            if status == .denied || status == .restricted {
                DispatchQueue.main.async {
                    result(FlutterError(
                        code: "CAMERA_DENIED",
                        message: "相机权限未开启，请在 设置 → 隐私与安全性 → 相机 中允许本 App 使用",
                        details: nil))
                }
                return
            }
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if !granted {
                        result(FlutterError(
                            code: "CAMERA_DENIED",
                            message: "相机权限未开启，请在 设置 → 隐私与安全性 → 相机 中允许本 App 使用",
                            details: nil))
                        return
                    }
                    presentQRScanner(from: self.window?.rootViewController) { text in
                        // 回传必须回主线程：Flutter 的 result 不是线程安全的
                        DispatchQueue.main.async {
                            result(text ?? NSNull())
                        }
                    }
                }
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - 获取单个资产的完整信息（用于「备份 vs 原图」对比）

    /// 返回 PHAsset 的全部可读元数据 + 资源清单（用于诊断一份照片到底由哪些文件组成）
    private func getAssetDetail(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let localIdentifier = args["localIdentifier"] as? String else {
            result(nil)
            return
        }

        PHPhotoLibrary.requestAuthorization { status in
            guard self.isPhotoLibraryAccessGranted(status) else {
                DispatchQueue.main.async { result(nil) }
                return
            }
            let fetchResult = PHAsset.fetchAssets(
                withLocalIdentifiers: [localIdentifier], options: nil)
            guard let asset = fetchResult.firstObject else {
                DispatchQueue.main.async { result(nil) }
                return
            }

            // 资源清单：一张照片可能由多份文件组成（ProRAW 的 DNG+JPEG、
            // 人像模式的深度图、HDR 的增益图、Live Photo 的配对视频…）
            var resourceList: [[String: Any]] = []
            for r in PHAssetResource.assetResources(for: asset) {
                resourceList.append([
                    "type": r.type.rawValue,
                    "uti": r.uniformTypeIdentifier,
                    // PHAssetResource 没有公开的文件大小属性，只能留 0。
                    // 曾经试过用 KVC (value(forKey: "fileSize")) 取，key 不存在时会抛
                    // Objective-C 异常直接闪退——KVC 读未定义 key 是崩溃，不是返回 nil。
                    "fileSize": 0,
                    "originalFilename": r.originalFilename,
                    ])
            }

            let location = asset.location
            // 「原始文件名」这个参数不在 PHAsset 上 —— 公开出处只有资源级的
            // `PHAssetResource.originalFilename`（主资源那份）。以前先试
            // safeKVC(asset, "originalFilename")，属性不存在恒为 nil，等于白读。
            var originalFilename =
                (resourceList.first?["originalFilename"] as? String) ?? ""
            if originalFilename.isEmpty {
                originalFilename = Self.safeKVC(asset, "originalFilename") as? String ?? ""
            }
            // PHAsset 压根没有 formatDescriptions 这个公开属性，KVC 也读不到，
            // 所以这个字段恒为空 —— 保留只会让人误读成「没有格式信息」。
            // 明确标成不可用，别让空值冒充结论。
            let subtypeInfo = Self.subtypeInfo(asset)
            let detail: [String: Any] = [
                "localIdentifier": asset.localIdentifier,
                "creationDate": asset.creationDate?.timeIntervalSince1970 ?? 0,
                "modificationDate": asset.modificationDate?.timeIntervalSince1970 ?? 0,
                "pixelWidth": asset.pixelWidth,
                "pixelHeight": asset.pixelHeight,
                "mediaType": self.mediaTypeString(asset.mediaType),
                "duration": asset.duration,
                "isFavorite": asset.isFavorite,
                "isHidden": asset.isHidden,
                "originalFilename": originalFilename,
                "subtypes": subtypeInfo["names"] ?? [],
                // 位掩码原值：names 没覆盖到的位也能靠它反推，不再靠猜
                "subtypeRawValue": subtypeInfo["rawValue"] ?? 0,
                // 「这张是否被编辑过」的**正确**字段（PHAsset 公开属性）。
                // 别用 contentEditingInput.adjustmentData 是否为 nil 来判断：
                // ProRAW 上它恒为 nil，会把已编辑的照片认成没编辑。
                "hasAdjustments": asset.hasAdjustments,
                "hasLocation": location != nil,
                "latitude": location?.coordinate.latitude ?? 0,
                "longitude": location?.coordinate.longitude ?? 0,
                "formatDescriptionsUnsupported": true,
                "resourceCount": resourceList.count,
                "resources": resourceList,
            ]
            DispatchQueue.main.async { result(detail) }
        }
    }

    /// 安全读取私有属性：先确认类里真的定义了这个属性，再用 KVC 取
    ///
    /// 为什么需要它：Objective-C 的 `value(forKey:)` 在 key 不存在时会抛
    /// `NSUnknownKeyException`，这是**崩溃**，不是返回 nil。
    /// 逐个属性先 `class_getProperty` 确认存在（沿继承链向上找），
    /// 不存在就直接返回 nil，从而把「可能闪退」变成「拿不到就留空」。
    private static func safeKVC(_ obj: NSObject, _ key: String) -> Any? {
        var cls: AnyClass? = object_getClass(obj)
        while let c = cls {
            if class_getProperty(c, key) != nil {
                return obj.value(forKey: key)
            }
            cls = class_getSuperclass(c)
        }
        return nil
    }

    /// mediaSubtypes 转成可读名称 + 原始位掩码
    ///
    /// ## 这里曾经是错的（2026-11-08 修正）
    ///
    /// 旧实现把「序号」当成了位掩码：拿 `PHAssetMediaSubtype(rawValue: 8)` 去
    /// `contains`，可 8 实际是 `.photoLive`（1 << 3）—— 于是**每一张实况照片都
    /// 被标成「RAW 原片」**，而真正的 ProRAW 一位都没命中（它的位根本不在
    /// 1…13 这张表里），`subtypes` 恒为空。
    ///
    /// 根因：`PHAssetMediaSubtype` 是 **OptionSet（按位）**，不是枚举序号。
    /// 「RAW 原片」这种相册里看得见的标记，恰恰就是被这个 bug 吞掉的。
    ///
    /// 现在改成直接用 SDK 成员判断（名字由编译器保证），并把 `rawValue`
    /// 原样返回 —— 万一某个位仍未被识别，也能凭 rawValue 反推，不用再猜。
    private static func subtypeInfo(_ asset: PHAsset) -> [String: Any] {
        let subtypes = asset.mediaSubtypes
        var names: [String] = []
        if subtypes.contains(.photoPanorama) { names.append("全景") }
        if subtypes.contains(.photoHDR) { names.append("HDR") }
        if subtypes.contains(.photoScreenshot) { names.append("截屏") }
        if subtypes.contains(.photoLive) { names.append("实况照片") }
        if subtypes.contains(.photoDepthEffect) { names.append("人像深度") }
        // ProRAW 的标记。它对应的正是相册里那个「RAW / 原片」说明，
        // 之前因为按序号猜位而从没读到过。
        //
        // 这里必须用位值而不是成员名：CI 实测
        // `error: type 'PHAssetMediaSubtype' has no member 'photoRAW'`
        // —— 当前 SDK 根本没这个成员。官方位定义是
        // `PHAssetMediaSubtypePhotoRAW = 1 << 5`（iOS 14+）。
        if subtypes.contains(PHAssetMediaSubtype(rawValue: 1 << 5)) {
            names.append("RAW 原片")
        }
        return ["names": names, "rawValue": Int(subtypes.rawValue)]
    }

    // MARK: - 查询相册资产是否仍存在

    /// 批量查询给定的 localIdentifier 是否还在相册中。
    /// 恢复前用它跳过「照片本来就没删」的条目，避免把同一张照片重复导入。
    private func checkAssetsExist(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let ids = args["localIdentifiers"] as? [String] else {
            result([])
            return
        }

        PHPhotoLibrary.requestAuthorization { status in
            guard self.isPhotoLibraryAccessGranted(status) else {
                DispatchQueue.main.async { result([]) }
                return
            }

            let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
            var existing: [String] = []
            fetchResult.enumerateObjects { asset, _, _ in
                existing.append(asset.localIdentifier)
            }
            DispatchQueue.main.async { result(existing) }
        }
    }

    // MARK: - 获取所有照片资源

    /// 读取实况播放效果：0=无/默认 1=循环 2=来回 3=长曝光
    ///
    /// ## 为什么用 KVC 而不是 `asset.playbackVariation`
    ///
    /// Apple 文档上确实有 `PHAsset.playbackVariation`（iOS 11+），但本仓库 CI
    /// 使用的 SDK 里 **Swift 接口没有这个成员**：
    /// `error: value of type 'PHAsset' has no member 'playbackVariation'`。
    /// 它仍然是运行时的 ObjC 属性（.NET 绑定里写着 `Export("playbackVariation")`），
    /// 所以用 KVC 读。
    ///
    /// ⚠️ `responds(to:)` 不能省：KVC 碰到不存在的键会抛 NSException 直接崩溃，
    /// 这正是当初读 `fileSize` 闪退的原因。探不到就返回 0（当作默认），不影响备份。
    private static func playbackVariationRaw(_ asset: PHAsset) -> Int {
        let selector = Selector(("playbackVariation"))
        guard asset.responds(to: selector) else { return 0 }
        return (asset.value(forKey: "playbackVariation") as? NSNumber)?.intValue ?? 0
    }

    private func fetchAllAssets(result: @escaping FlutterResult) {
        PHPhotoLibrary.requestAuthorization { status in
            guard self.isPhotoLibraryAccessGranted(status) else {
                DispatchQueue.main.async { result([]) }
                return
            }

            let fetchOptions = PHFetchOptions()
            fetchOptions.sortDescriptors = [
                NSSortDescriptor(key: "creationDate", ascending: false)
            ]

            let allAssets = PHAsset.fetchAssets(with: fetchOptions)
            var assetsList: [[String: Any]] = []
            // 相册归属：先反向建「资产 → 相册标题」，再逐资产查表。
            // 不能对每张照片单独调 fetchAssetCollectionsContaining —— 全库三万张
            // 就是三万次查询，扫描会从秒级变成分钟级。
            let albumMap = Self.albumTitlesByAsset()

            // 并列组内的抓取序号（tieIndex）
            //
            // 为什么需要：相册里「复制」出来的副本与原图 `creationDate` **逐位相同**，
            // 两者在排序上是并列项，谁在前只能靠 iOS 内部的次级排序键。抓取用
            // `creationDate` 倒序，同一时间戳内也按内部次序倒序返回 —— 所以
            // **抓取序号 0 = 相册里显示的最后一张**，恢复时按 tieIndex 降序写回
            // 就能还原真实次序。
            //
            // 不能靠「记录文件的行序」推断：记录是跨多次备份追加的，分批备份或
            // 指定照片时，行序等于用户的勾选顺序，与相册次序无关（2026-12-13 实测踩到）。
            var tieCounters: [Double: Int] = [:]

            allAssets.enumerateObjects { asset, _, _ in
                let created = asset.creationDate?.timeIntervalSince1970 ?? 0
                let tie = tieCounters[created] ?? 0
                tieCounters[created] = tie + 1
                let assetDict: [String: Any] = [
                    "localIdentifier": asset.localIdentifier,
                    "creationDate": created,
                    "tieIndex": tie,
                    // 实况播放效果（iOS 11+ 公开属性）：0=无/默认 1=循环 2=来回 3=长曝光
                    //
                    // 这是判断「循环/来回/长曝光」的官方途径。配方里也能读到
                    // （AutoLoop 的 settings.flavor），但那是私有 JSON 结构，且
                    // 6.4KB 的配方超过调试页回读上限会被截断 —— 用这个字段更稳。
                    "playbackVariation": Self.playbackVariationRaw(asset),
                    "mediaType": self.mediaTypeString(asset.mediaType),
                    "isLivePhoto": asset.mediaSubtypes.contains(.photoLive),
                    "pixelWidth": asset.pixelWidth,
                    "pixelHeight": asset.pixelHeight,
                    "duration": asset.duration,
                    // 所属用户相册的标题（可能多个）。存标题不存 localIdentifier：
                    // 后者换设备就失效，而恢复时本来就该按名字找/建相册。
                    "albums": albumMap[asset.localIdentifier] ?? [],
                ]
                assetsList.append(assetDict)
            }

            DispatchQueue.main.async {
                result(assetsList)
            }
        }
    }

    /// 全库「资产 → 所属用户相册标题」
    ///
    /// 为什么反向遍历：`fetchAssetCollectionsContaining` 是单资产查询，全库三万张
    /// 就要查三万次；反过来先取相册、再取每个相册里的资产 id，相册通常只有几个，
    /// 代价从 O(资产数) 降到 O(相册数)。
    ///
    /// 只收 `.albumRegular`（用户自建相册）：智能相册（最近项目 / 收藏 / 截图）
    /// 由系统按规则自动生成，恢复时无需也无法重建；`.albumSyncedAlbum` 来自
    /// iTunes 同步，App 无权重建议。
    private static func albumTitlesByAsset() -> [String: [String]] {
        var map: [String: [String]] = [:]
        let albums = PHAssetCollection.fetchAssetCollections(
            with: .album, subtype: .albumRegular, options: nil)
        albums.enumerateObjects { collection, _, _ in
            guard let title = collection.localizedTitle, !title.isEmpty else { return }
            let inAlbum = PHAsset.fetchAssets(in: collection, options: nil)
            inAlbum.enumerateObjects { asset, _, _ in
                var titles = map[asset.localIdentifier] ?? []
                if !titles.contains(title) { titles.append(title) }
                map[asset.localIdentifier] = titles
            }
        }
        return map
    }

    /// 把恢复出来的资产加回它原来的相册（按标题查找，缺失则新建）
    ///
    /// 相册内的先后顺序不单独记录：相册按拍摄时间排列，而拍摄时间已按亚秒精度
    /// 还原，顺序自然正确；iOS 相册本身也不支持手动拖拽排序，不必为此引入
    /// insertAssets 的越界风险。
    private func addAssetsToAlbums(
        call: FlutterMethodCall, result: @escaping FlutterResult
    ) {
        guard let args = call.arguments as? [String: Any],
              let assetId = args["localIdentifier"] as? String,
              let titles = args["albums"] as? [String], !titles.isEmpty else {
            result(["added": 0])
            return
        }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
        guard let asset = fetch.firstObject else {
            result(["added": 0, "error": "资产不存在"])
            return
        }

        var existing: [String: PHAssetCollection] = [:]
        let albums = PHAssetCollection.fetchAssetCollections(
            with: .album, subtype: .albumRegular, options: nil)
        albums.enumerateObjects { c, _, _ in
            if let t = c.localizedTitle, !t.isEmpty, existing[t] == nil { existing[t] = c }
        }

        func addToExisting() {
            var lookup: [String: PHAssetCollection] = [:]
            let all = PHAssetCollection.fetchAssetCollections(
                with: .album, subtype: .albumRegular, options: nil)
            all.enumerateObjects { c, _, _ in
                if let t = c.localizedTitle, !t.isEmpty, lookup[t] == nil { lookup[t] = c }
            }
            PHPhotoLibrary.shared().performChanges({
                for title in titles {
                    guard let collection = lookup[title],
                          let change = PHAssetCollectionChangeRequest(for: collection)
                    else { continue }
                    change.addAssets([asset] as NSArray)
                }
            }) { ok, error in
                DispatchQueue.main.async {
                    result([
                        "added": ok ? titles.count : 0,
                        "error": error?.localizedDescription ?? "",
                    ])
                }
            }
        }

        // 缺失的相册先建：creationRequestForAssetCollection 拿到的是 placeholder，
        // 不能在同一次变更里直接塞资产，所以建完重新查询再 addAssets。
        let missing = titles.filter { existing[$0] == nil }
        if missing.isEmpty {
            addToExisting()
            return
        }
        PHPhotoLibrary.shared().performChanges({
            for title in missing {
                PHAssetCollectionChangeRequest
                    .creationRequestForAssetCollection(withTitle: title)
            }
        }) { _, _ in
            addToExisting()
        }
    }

    // MARK: - 资源导出与端到端校验

    /// PHAssetResourceType → 可读名称（与 Dart 侧 AssetResourceInfo.typeLabel 保持一致）
    private static func resourceTypeName(_ t: PHAssetResourceType) -> String {
        switch t {
        case .photo: return "photo"
        case .video: return "video"
        case .pairedVideo: return "pairedVideo"
        case .fullSizePhoto: return "fullSizePhoto"
        case .fullSizeVideo: return "fullSizeVideo"
        case .fullSizePairedVideo: return "fullSizePairedVideo"
        case .alternatePhoto: return "alternatePhoto"
        // 2026-10-19 补：这两个**确实存在**。早先写 `.adjustment` 被 CI 拦下，
        // 当时误判成「整组没导出」，实际只是名字敲错了。
        case .adjustmentData: return "adjustmentData"
        case .adjustmentBasePhoto: return "adjustmentBasePhoto"
        // 注意：poster / alternateVideo / alternatePairedVideo / fullSizePoster
        // 在 PHAssetResourceType 里并不存在（它们只出现在旧文档与网络资料里），
        // 写进 switch 会编译失败。遇到未知值由 default 兜底。
        default: return "type(\(t.rawValue))"
        }
    }

    /// 把单个资源**整体读进内存**（与详情页 `getAssetFullInfo` 完全相同的读法）
    ///
    /// ## 为什么附加资源要改成这个读法
    ///
    /// 实况照片连读多个资源时，`Adjustments.plist` 会**稳定**拿到 AAE 的字节
    ///（2026-12-12 实测 9/9 复现：导出字节数与 AAE 完全相同，落盘文件逐字节等于 .aae）。
    /// 而详情页用「整体读进内存 + 内存里算哈希」的写法，读同一个资源从来没错过。
    /// 两者唯一的结构差别是导出时边读边写文件句柄，所以附加资源改成
    /// 「先整体读进内存 → 再一次性写盘」。附加资源都是 KB~MB 级
    ///（渲染图约 2 MB、视频约 6 MB），进内存没有压力。
    ///
    /// 另外每次都用**全新的** `PHAssetResourceRequestOptions`：共用同一个实例
    /// 是另一个可疑的串数据来源，顺手排除。
    private func readResourceIntoMemory(
        _ resource: PHAssetResource,
        completion: @escaping (Result<(data: Data, sha256: String), Error>) -> Void
    ) {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        var buffer = Data()
        var hasher = SHA256()
        PHAssetResourceManager.default().requestData(
            for: resource,
            options: options,
            dataReceivedHandler: { chunk in
                buffer.append(chunk)
                hasher.update(data: chunk)
            },
            completionHandler: { error in
                if let error = error {
                    completion(.failure(error))
                    return
                }
                let hex = hasher.finalize()
                    .map { String(format: "%02x", $0) }.joined()
                completion(.success((data: buffer, sha256: hex)))
            }
        )
    }

    /// 导出单个资源：边接收边写盘边算 SHA256
    ///
    /// ## 为什么不用 writeData(for:toFile:)
    /// 它不给流式回调，无法在写盘的同时算哈希，只能事后再把文件读一遍
    /// （一张 59MB 的 DNG 就多读一次）。`requestData` 的 dataReceivedHandler
    /// 是分块给的，可以边收边更新哈希 —— **零额外 IO**。
    ///
    /// ## 这个 hash 有什么用
    /// 它是「手机原图资源」的哈希，与接收端对**落盘字节**算出的哈希是
    /// 两个**独立来源**。两者一致才能证明：从原图到磁盘这条链路没出错。
    /// 接收端自己算的哈希只能证明传输没损坏，证明不了「导出的内容就是原图」。
    private func exportResource(
        _ resource: PHAssetResource,
        to targetURL: URL,
        options: PHAssetResourceRequestOptions,
        completion: @escaping (Result<(sha256: String, bytes: Int), Error>) -> Void
    ) {
        let directory = targetURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: nil)
        try? FileManager.default.removeItem(at: targetURL)

        guard FileManager.default.createFile(atPath: targetURL.path, contents: nil),
              let handle = FileHandle(forWritingAtPath: targetURL.path) else {
            completion(.failure(NSError(
                domain: "PhotoBackup", code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "无法创建文件 \(targetURL.lastPathComponent)"])))
            return
        }

        var hasher = SHA256()
        var total = 0
        PHAssetResourceManager.default().requestData(
            for: resource,
            options: options,
            dataReceivedHandler: { data in
                hasher.update(data: data)
                handle.write(data)
                total += data.count
            },
            completionHandler: { error in
                handle.closeFile()
                if let error = error {
                    // 半截文件留在沙盒里会被下次上传当成正常文件，先清掉
                    try? FileManager.default.removeItem(at: targetURL)
                    completion(.failure(error))
                    return
                }
                let hex = hasher.finalize()
                    .map { String(format: "%02x", $0) }.joined()
                completion(.success((sha256: hex, bytes: total)))
            }
        )
    }

    /// 统计一个资产的全部资源构成（用于「资源完整度」核对）
    ///
    /// 只取类型与文件名，不读内容，因此很快，可以每次备份都算。
    private static func resourceSummary(_ asset: PHAsset) -> [String: Any] {
        let resources = PHAssetResource.assetResources(for: asset)
        var primaryTypes: [String] = []
        var auxiliaryTypes: [String] = []
        for r in resources {
            let label = resourceTypeName(r.type)
            switch r.type {
            case .photo, .video, .pairedVideo, .fullSizePhoto, .fullSizeVideo:
                primaryTypes.append(label)
            default:
                // 深度图 / 增益图 / 海报等：这些是「多出来的资源」，
                // ProRAW 的 DNG+JPEG 也落在这里 —— 少导了就是丢内容
                auxiliaryTypes.append(label)
            }
        }
        return [
            "total": resources.count,
            "primary": primaryTypes,
            "auxiliary": auxiliaryTypes,
        ]
    }

    /// 计算已落盘文件的 SHA256（分块读，不把大文件整个塞进内存）
    ///
    /// 用于「系统导出」的路径：AVAssetExportSession 自己写文件，不给流式回调，
    /// 只能在导出完成后读回来算。这是权衡后的取舍 —— 视频走的是系统转封装，
    /// 想边写边算就得自己重写封装逻辑，代价远大于多读一次。
    private func sha256OfFile(at path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { handle.closeFile() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1 << 20)  // 1MB 一块
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 判断一个资源是否值得备份，并给它一个 role。返回 nil = 不备份。
    ///
    /// ## 为什么不能只看 PHAssetResourceType 的优先级
    /// 实测（2026-10-11）：一个开了「风格」的 ProRAW 资产有 4 个资源
    ///   photo         IMG_6550.DNG      com.adobe.raw-image       ← RAW 原图
    ///   poster        Adjustments.plist  com.apple.property-list   ← 编辑指令（风格记在这）
    ///   type(16)      IMG_6550O.aae     apple-adjustment-envelope ← 编辑数据
    ///   fullSizeVideo FullSizeRender.jpg public.jpeg              ← 渲染结果
    ///
    /// 旧逻辑「按 type 优先级挑一个」挑中的是渲染后的 JPEG，
    /// **真正的 DNG 被跳过** —— 恢复后相册认不出 RAW。
    ///
    /// ## role 含义
    ///   main          主演示资源（相册里看到的那份）
    ///   raw           RAW 原图（ProRAW 的 DNG）
    ///   pairedVideo   Live Photo 配对视频
    ///   adjustment    Adjustments.plist（用户选的风格）
    ///   adjustmentAAE .aae 编辑数据封装
    ///   alternate     其他格式版本
    private static func classifyResource(_ r: PHAssetResource) -> String? {
        let uti = r.uniformTypeIdentifier.lowercased()

        // 编辑指令：体积很小但决定了「风格」，绝不能丢
        if uti.contains("adjustment-envelope") { return "adjustmentAAE" }
        if uti.contains("property-list") { return "adjustment" }

        // ProRAW 的**渲染图**：iOS 生成的文件名固定是 FullSizeRender.*，
        // UTI 是 public.jpeg / public.heic。
        //
        // ## 为什么必须靠文件名识别，不能靠槽位
        //
        // 上一版把 render 分支挂在 `case .video, .fullSizeVideo` 上，
        // 结果运行时**根本没走到**（日志三次都是 `role=main`）。
        // 原因：`switch` 匹配的是 Swift 枚举成员，不是 rawValue 数字。
        // 实测（2026-10-18，同一台开了风格的 ProRAW iPhone）：
        //   · FullSizeRender.jpg  type.rawValue = **5** = `.fullSizePhoto`
        //   · `.alternatePhoto`    rawValue = **4**
        // 5 号正是 `.fullSizePhoto`，于是落进下面那档
        // `case .photo, .fullSizePhoto, .alternatePhoto` 被判成 "main"。
        //
        // 后果是渲染图与 Adjustments.plist、.aae 三者都映射到
        // `.alternatePhoto`，iOS 只收一个 → 滤镜丢失。
        //
        // 文件名 + UTI 双重特征，不依赖任何枚举编号，最稳。
        let fname = r.originalFilename.lowercased()
        if fname.hasPrefix("fullsizerender"),
           uti.contains("image") || uti.contains("jpeg") || uti.contains("heic") {
            AppDelegate.appendLogLine(
                "[info] classify 命中 render 分支 type(\(r.type.rawValue))"
                + " uti=\(r.uniformTypeIdentifier) 文件=\(r.originalFilename)")
            return "render"
        }

        // RAW 原图
        if isRawUTI(uti) { return "raw" }

        switch r.type {
        // 两个配对视频必须分开：原始静帧配 `.pairedVideo`，渲染静帧配
        // `.fullSizePairedVideo`。合成一个 role 会让两者写同一个文件名
        //（互相覆盖、哈希校验失败），恢复时也会少写一个 —— 实测少写
        // `.fullSizePairedVideo` 后，写入了渲染静帧的实况照片「滤镜有了但实况没了」。
        case .pairedVideo:
            return "pairedVideo"
        case .fullSizePairedVideo:
            return "fullSizePairedVideo"
        case .photo, .fullSizePhoto, .alternatePhoto:
            return "main"
        case .video, .fullSizeVideo:
            // 真正的视频资源走到这里。若它的 UTI 却是静态图（ProRAW 渲染图
            // 曾被观察到落在非视频槽，因此上面已按文件名提前拦下），
            // 仍按渲染图处理，免得它冒充 main 去抢编辑指令的槽位。
            if uti.contains("image") || uti.contains("jpeg") || uti.contains("heic") {
                return "render"
            }
            return "main"
        default:
            // 枚举里未识别的类型：只有 UTI 确实是媒体格式时才备份，
            // 纯数据类（缩略图描述、内部索引）跳过，避免备份垃圾
            if uti.contains("image") || uti.contains("video")
                || uti.contains("quicktime") || uti.contains("audio") {
                return "alternate"
            }
            return nil
        }
    }

    /// UTI 是否是 RAW 原图。
    ///
    /// 单一事实来源：分类、选主文件、选扩展名都走这里，
    /// 避免「一边认为是 RAW、一边当成普通照片」这种自相矛盾。
    private static func isRawUTI(_ uti: String) -> Bool {
        let u = uti.lowercased()
        return u.contains("raw-image") || u.contains("dng")
            || u.contains("adobe.raw") || u.contains("x-adobe")
    }

    /// PHAssetResourceType.rawValue → 可读名称（仅用于日志与诊断）
    ///
    /// ## 这张表曾经把排查带进沟里
    ///
    /// 旧表把 4 标成 `fullSizePhoto`、5 标成 `fullSizeVideo`，
    /// 于是我们认定「ProRAW 渲染图在 fullSizeVideo 槽」，
    /// 并据此把 render 分支挂在 `case .video, .fullSizeVideo` 上 —— 结果运行时
    /// 一次都没走到（日志恒为 `role=main`），因为 `switch` 匹配的是枚举成员，
    /// 5 号实际落在 photo 家族那一档。
    ///
    /// 目前 **4 / 5 两个编号是实测确认的**（2026-10-18，取自写入与回读日志）：
    ///   · 4 = `.alternatePhoto` ← 日志 `✓ 附加资源成功 kind=alternate type=4`
    ///   · 5 = `.fullSizePhoto`  ← 日志 `✓ 附加资源成功 kind=fullSizePhoto type=5`
    /// 7（Adjustments.plist 所在）与 16（.aae 所在）尚未验证归属，
    /// 宁可标成 `type(n)` 也不猜——猜错编号会再次把排查带进沟里。
    private static func resourceTypeName(_ raw: Int) -> String {
        let names: [Int: String] = [
            1: "photo", 2: "video", 3: "pairedVideo",
            4: "alternatePhoto",
            5: "fullSizePhoto",
            7: "adjustmentData",
            8: "adjustmentBasePhoto",
            16: "type(16)", // 实测：.aae 落在这一槽，枚举归属未确认
        ]
        return names[raw] ?? "type(\(raw))"
    }

    /// 选出「主演示文件」，同时产出**每个资源的诊断明细**。
    ///
    /// ## 为什么 RAW 本体优先于渲染图
    ///
    /// 实测（2026-10-18，一台开了「风格」的 ProRAW iPhone）资源构成：
    ///
    /// ```text
    /// [photo]         IMG_6699.DNG         com.adobe.raw-image
    /// [poster]        Adjustments.plist    com.apple.property-list
    /// [type16]        IMG_6699O.aae        com.apple.photos.apple-adjustment-envelope
    /// [fullSizeVideo] FullSizeRender.jpg   public.jpeg
    /// ```
    ///
    /// **iOS 把 ProRAW 的原始 DNG 放在 photo 主槽位**，渲染图另开一个槽；
    /// 相册里显示「RAW」正是跟着这个主槽位走的。
    ///
    /// 旧实现按槽位优先级（fullSizePhoto → photo → alternatePhoto → …）挑，
    /// 结果挑中 `FullSizeRender.jpg`：备份出去的主文件成了 8MB 渲染 JPEG，
    /// 67MB 的 DNG 被降级成附加资源。恢复时 DNG 走 `.alternatePhoto` 挂载，
    /// 相册就显示成「JPEG + raw」、体积也变小，与原图对不上。
    ///
    /// 现在改为 **UTI 判定为 RAW 的资源当主文件**，渲染图降级为附加资源，
    /// 写回相册时 photo 主槽位重新装上 DNG，显示结构与原图一致。
    ///
    /// 规则 2（无 RAW 的普通资产）保持旧行为不变，避免回归。
    ///
    /// - Parameter rawResourceCount: `PHAssetResource` 原始总数，
    ///   用来暴露「有多少资源被 classifyResource 丢弃了」。
    /// - Returns: 主资源（nil = 无可备份资源）+ 诊断明细数组
    private static func pickPrimaryResource(
        _ classified: [(resource: PHAssetResource, role: String)],
        rawResourceCount: Int,
        preferOriginal: Bool = false
    ) -> (primary: PHAssetResource?, debug: [[String: Any]]) {
        var primary: PHAssetResource?
        var reason = "(未选中任何资源)"

        // 规则 1：UTI 带 RAW 特征的才是「原图本体」
        if let hit = classified.first(where: {
            isRawUTI($0.resource.uniformTypeIdentifier)
        }) {
            primary = hit.resource
            reason = "规则1 UTI 判定 RAW 本体: \(hit.resource.originalFilename)"
        }

        // 规则 2：没有 RAW 的普通资产，沿用槽位优先级（与旧行为一致）
        if primary == nil {
            // **有编辑的资产（实况照片、人像模式、任何 hasAdjustments）例外**：
            // 取**原始静帧**（.photo）当主文件，和 RAW 的「原片当主文件」同一个思路 ——
            // 编辑效果靠「配方 + 渲染图」两个附加资源还原。
            //
            // 为什么不能取渲染图：渲染图一旦当了主文件，它就不在附加资源里，
            // 「配方 + 渲染图」这一对永远凑不齐，写入时被成对规则直接拒绝。
            // 2026-12-12 真机实测两次：实况照片（滤镜没了 / 实况没了）、
            // 人像模式 IMG_8369（高调单色光）直接恢复失败，都是这个原因。
            var order: [PHAssetResourceType] = [
                .fullSizePhoto, .photo, .alternatePhoto,
                .fullSizeVideo, .video,
            ]
            if preferOriginal {
                order = [.photo, .fullSizePhoto, .alternatePhoto, .fullSizeVideo, .video]
            }
            for t in order {
                if let hit = classified.first(where: { $0.resource.type == t }) {
                    primary = hit.resource
                    reason = "规则2 槽位优先级命中: \(resourceTypeName(t.rawValue))"
                    break
                }
            }
        }

        // 规则 3：兜底
        if primary == nil, let hit = classified.first(where: { $0.role == "main" }) {
            primary = hit.resource
            reason = "规则3 兜底按 role==main"
        }

        var debug: [[String: Any]] = classified.enumerated().map { i, item in
            [
                "index": i,
                "typeRawValue": Int(item.resource.type.rawValue),
                "typeName": resourceTypeName(item.resource.type.rawValue),
                "uti": item.resource.uniformTypeIdentifier,
                "filename": item.resource.originalFilename,
                "role": item.role,
                "isPrimary": item.resource === primary,
            ] as [String: Any]
        }
        debug.append(["summary": "primaryReason=\(reason)"])
        debug.append(["summary": "rawResourceCount=\(rawResourceCount)"])
        debug.append(["summary": "classifiedCount=\(classified.count)"])
        debug.append(["summary": "skippedCount=\(rawResourceCount - classified.count)"])

        return (primary, debug)
    }

    /// 组装导出结果（路径 + 内容哈希 + 资源构成），返回给 Dart
    private func exportResult(
        path: String, sha256: String, bytes: Int, summary: [String: Any]
    ) -> [String: Any] {
        var out: [String: Any] = [
            "path": path,
            "sha256": sha256,
            "bytes": bytes,
        ]
        for (k, v) in summary { out[k] = v }
        return out
    }

    /// 把主资源的原始文件名与 UTI 补进导出结果
    ///
    /// ## 为什么必须补
    ///
    /// 落盘名是「拍摄时间 + 资产 ID 前 12 位」（`20261108_222035_1024ED87E919.dng`），
    /// 它只解决「跨设备唯一、不互相覆盖」。可备份完成后，人看着这个文件名
    /// 根本对不上相册里的 `IMG_7677.DNG` —— 之前只给附加资源带了
    /// `originalFilename`/`uti`，主文件这两个字段一路为 null，等于把
    /// 「它本来叫什么」永久丢了。清单是手机沙盒丢失后唯一还能解释备份的地方，
    /// 这两个字段必须落进清单。
    ///
    /// 只做只读的属性读取，不碰资源字节，失败也不影响导出本身。
    private func attachPrimaryIdentity(
        _ payload: [String: Any], resource: PHAssetResource?
    ) -> [String: Any] {
        guard let resource = resource else { return payload }
        var out = payload
        out["primaryFilename"] = resource.originalFilename
        out["primaryUti"] = resource.uniformTypeIdentifier
        return out
    }

    // MARK: - 写入照片到相册

/// 写入照片，**并把附加资源一起挂上去**（GAP-R1 / GAP-R2）
///
/// ## 关键限制：资源只能在**创建时**添加
/// `PHAssetCreationRequest` 只存在于创建流程中；资产创建完成后，
/// **没有公开 API 可以再往已有资产上追加资源**。
/// 所以「先建主文件、再补 DNG」这种思路技术上走不通，
/// 只能一次性把全部资源交给 `addResource`。
///
/// ## 为什么必须逐级降级重试
/// 实测（2026-10-11）：带编辑指令（Adjustments.plist / .aae）写入时
/// `performChanges` 整体失败 —— 因为 PHAssetResourceType **没有公开的
/// adjustment 枚举成员**，塞进去的 plist / aae 相册不认。
/// 一次失败就整条放弃的话，主文件和 62MB 的 DNG 都会丢。
/// 因此改成逐级降级：能带多少带多少，绝不让「风格」拖累「原图」。
///
/// 返回：{ id, written, failed, warning, error }
    /// 写入资源时的创建选项：只把原始文件名交回去
    ///
    /// ## 为什么只设文件名、不设 UTI
    ///
    /// 主资源的类型由**文件内容**决定（DNG 头本身就是 RAW）。人为指定
    /// `uniformTypeIdentifier` 反而可能让 iOS 把它当成别的东西 ——
    /// 恢复出来的 ProRAW 丢了 RAW 标记就属于这种自伤。
    /// 附加资源（plist / .aae）那边必须设 UTI，因为它们的类型只能靠声明。
    ///
    /// 返回 nil 表示「没有原名可用」，此时 `addResource` 收到 nil 选项，
    /// 行为与旧版完全一致（相册回退到显示暂存文件名）。
    private static func creationOptions(
        originalFilename: String?,
        fileURL: URL? = nil
    ) -> PHAssetResourceCreationOptions? {
        guard let name = originalFilename, !name.isEmpty else { return nil }
        let options = PHAssetResourceCreationOptions()
        // 只取最后一段：清单里的名字万一带了路径，整串塞进 originalFilename 会被相册拒收
        var filename = URL(fileURLWithPath: name).lastPathComponent
        // 扩展名必须与真实文件一致：编辑过的实况照片，主图在系统里的原名是
        // FullSizeRender.jpg，但导出的字节其实是 HEIC。名字与内容对不上时
        // iOS 会把这次 addResource 判为无效，整条写入直接失败（错误还被 try? 吞掉）。
        if let fileURL = fileURL {
            let actualExt = fileURL.pathExtension.lowercased()
            let namedExt = (filename as NSString).pathExtension.lowercased()
            if !actualExt.isEmpty && namedExt != actualExt {
                let stem = (filename as NSString).deletingPathExtension
                filename = "\(stem.isEmpty ? "asset" : stem).\(actualExt)"
            }
        }
        options.originalFilename = filename
        return options
    }

private func savePhotoWithExtras(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
          let filePath = args["filePath"] as? String,
          let creationDateTimeInterval = args["creationDate"] as? Double else {
        result(["id": NSNull(), "error": "参数不完整"])
        return
    }
    let fileURL = URL(fileURLWithPath: filePath)
    guard FileManager.default.fileExists(atPath: filePath) else {
        result(["id": NSNull(), "error": "主文件不存在"])
        return
    }
    // 主文件原名：清单里记着 iOS 里的原始文件名（IMG_7677.DNG），
    // 写回相册才能让恢复结果看起来是「自己的照片」而不是一串时间戳。
    // 旧备份没有该字段时传空 → options 为 nil，行为与以前完全一致。
    let mainOptions = Self.creationOptions(originalFilename: args["mainFilename"] as? String, fileURL: fileURL)

    // 实况照片：主图之外还要把配对视频一起写进去，否则恢复出来只是一张静态照片。
    // 视频可选 —— 普通照片/视频/旧备份不会传这两个参数。
    let videoURL: URL? = (args["videoPath"] as? String).map { URL(fileURLWithPath: $0) }
    let videoOptions = Self.creationOptions(
        originalFilename: args["videoFilename"] as? String, fileURL: videoURL)
    if let v = videoURL, !FileManager.default.fileExists(atPath: v.path) {
        result(["id": NSNull(), "error": "配对视频不存在，未导入"])
        return
    }

    // 槽位编号实测：Apple 文档**不给 rawValue**，只能跑出来看。
    // 这条日志一次性钉死全部编号，以后写槽位逻辑不必再靠猜。
    AppDelegate.appendLogLine(
        "[info] 槽位编号实测 photo=\(PHAssetResourceType.photo.rawValue)"
        + " alternatePhoto=\(PHAssetResourceType.alternatePhoto.rawValue)"
        + " fullSizePhoto=\(PHAssetResourceType.fullSizePhoto.rawValue)"
        + " adjustmentData=\(PHAssetResourceType.adjustmentData.rawValue)"
        + " adjustmentBasePhoto=\(PHAssetResourceType.adjustmentBasePhoto.rawValue)")

    // 附加资源：[{restoreType, path, uti, filename}]
    //
    // ## 为什么要带 PHAssetResourceCreationOptions
    //
    // 只给 fileURL 时 iOS 只能靠扩展名猜这是什么东西。相机原始 AAE 与
    // Adjustments.plist 都是 XML plist，猜错的后果是编辑数据被当成别的
    // 资源收下、或整批被拒。备份里本来就存了 uti 和原始文件名，
    // 原样交回去是零成本的确定信息（oi 仓库真机验证过这条路径）。
    struct Extra {
        let type: PHAssetResourceType
        let url: URL
        let kind: String
        let options: PHAssetResourceCreationOptions
    }
    var extras: [Extra] = []
    // 没有公开创建槽位、只能留在备份里的资源（如实计入「部分恢复」）
    var skipped: [String] = []
    if let list = args["extraResources"] as? [[String: Any]] {
        for item in list {
            guard let p = item["path"] as? String,
                  FileManager.default.fileExists(atPath: p) else {
                result(["id": NSNull(), "error": "附加资源缺失，未导入"])
                return
            }
            let kind = item["restoreType"] as? String ?? "alternate"
            guard let t = Self.phAssetResourceType(forRestoreType: kind) else {
                // `auto` 是 Dart 侧**主动要求不写**（交回 iOS 自己生成），
                // 不是出错，两者必须分开记 —— 否则日志里全是「失败」，
                // 真正该警觉的失败反而被淹没。
                if kind == "auto" {
                    AppDelegate.appendLogLine(
                        "[info] 附加资源按 restoreType=auto 交回 iOS 自己生成"
                        + " 文件=\(URL(fileURLWithPath: p).lastPathComponent)")
                } else {
                    // 相机 AAE（槽位 16）没有公开创建类型，只能留着。
                    // 以前是静默 `continue`：资源凭空消失，连「少了谁」都查不到。
                    skipped.append(kind)
                    AppDelegate.appendLogLine(
                        "[warn] 附加资源没有公开写入槽位，保留在备份里 kind=\(kind)"
                        + " 文件=\(URL(fileURLWithPath: p).lastPathComponent)")
                }
                continue
            }
            if t == .photo {
                result(["id": NSNull(), "error": "附加资源不能占用主槽位 .photo，未导入"])
                return
            }
            if extras.contains(where: { $0.type == t }) {
                result(["id": NSNull(), "error": "资源槽位重复 type(\(t.rawValue))，未导入"])
                return
            }
            let options = PHAssetResourceCreationOptions()
            if let name = item["filename"] as? String, !name.isEmpty {
                options.originalFilename = URL(fileURLWithPath: name).lastPathComponent
            }
            if let uti = item["uti"] as? String, !uti.isEmpty {
                options.uniformTypeIdentifier = uti
            }
            extras.append(Extra(
                type: t, url: URL(fileURLWithPath: p), kind: kind, options: options))
        }
    }

    // ## 编辑配方与渲染图必须成对
    //
    // iOS 重建最近一次编辑靠的是「指令 + 基图」这一对：配方给出操作，
    // 渲染图给出当前呈现。只给其中一个，iOS 就自己推一个出来 ——
    // 推错的结果正是前几轮看到的灰白副本。与其让它猜，不如当场拒绝。
    //
    // ios_photo_backup_openai 的真机结论：三者一次性提交时 iOS 全部接受，
    // 副本在系统相册里滤镜名、强度、RAW 标记、还原再编辑都正常。
    // 实验开关：调试通道用 allowUnpaired 单独写配方，验证 iOS 会不会按配方
    // 自己重渲染。正常恢复路径永远走下面的成对检查。
    let allowUnpaired = (args["allowUnpaired"] as? Bool) ?? false
    let hasRecipe = extras.contains { $0.type == .adjustmentData }
    let hasRender = extras.contains { $0.type == .fullSizePhoto }
    if hasRecipe != hasRender && !allowUnpaired {
        AppDelegate.appendLogLine(
            "[error] 编辑配方与渲染图不成对，拒绝导入"
            + "（有配方=\(hasRecipe) 有渲染图=\(hasRender)）")
        result(["id": NSNull(), "error": "当前编辑配方与渲染图必须同时存在，未导入"])
        return
    }

        let creationDate = Date(timeIntervalSince1970: creationDateTimeInterval / 1000.0)

        // ## 为什么不再逐级降级
        //
        // 旧实现有一条 5 级阶梯：全都要 → 剥掉编辑资源 → 只剩主文件。
        // 它的前提是「编辑指令必然被拒」，而那个前提来自错误的槽位映射
        //（把 7 号公开的 .adjustmentData 当成了基图槽）。
        //
        // 映射修好后，阶梯反而成了**遮羞布**：iOS 重建失败时悄悄降级成
        // 只写主文件，恢复照样报"成功"，但滤镜没了还看不出来。
        // 现在只提交一次，失败就是失败，错误原样交给 Dart。
        let attempts: [[Extra]] = [extras]

    func attempt(_ index: Int, lastError: String?) {
        let batch = attempts[index]
        var newId: String?
        var failure: String?

        // ---- 诊断日志：这一轮到底往相册里塞了什么 ----
        // 只写 console 的 print 在用户侧是看不见的（要接 Xcode），
        // 而「哪个资源被拒」恰恰只能在手机上复现，所以必须落盘。
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let mainBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mainUTI = (try? UTType(filenameExtension: fileURL.pathExtension))?
            .preferredFilenameExtension ?? fileURL.pathExtension
        let batchDesc = batch.map { e -> String in
            let sz = (try? FileManager.default.attributesOfItem(atPath: e.url.path))?[.size]
            return "\(e.kind)→type(\(e.type.rawValue)):\(e.url.lastPathComponent)[\(((sz as? NSNumber)?.int64Value) ?? 0)B]"
        }.joined(separator: ", ")
        AppDelegate.appendLogLine(
            "[info] 写入相册 第\(index + 1)/\(attempts.count)次尝试"
            + " 主文件=\(fileURL.lastPathComponent)(\(mainUTI), \(mainBytes)B)"
            + " 本批附加=\(batch.count)/\(attempts[0].count) 个 [\(batchDesc)]"
        )

        PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            // 主文件用 .photo 写入 —— 这是最稳的路径
            do {
                try request.addResource(with: .photo, fileURL: fileURL, options: mainOptions)
                AppDelegate.appendLogLine("[info]   ✓ 主文件写入成功")
            } catch {
                failure = "主文件写入被拒: \(error.localizedDescription)"
                AppDelegate.appendLogLine("[error]   ✗ 主文件写入被拒: \(error.localizedDescription)")
                return
            }
            for e in batch {
                do {
                    try request.addResource(with: e.type, fileURL: e.url, options: e.options)
                    AppDelegate.appendLogLine(
                        "[info]   ✓ 附加资源成功 kind=\(e.kind) type=\(e.type.rawValue) 文件=\(e.url.lastPathComponent)"
                    )
                } catch {
                    // 单个资源失败不应该毁掉整批：photo 已经加进去了
                    failure = "附加资源(\(e.kind))写入被拒: \(error.localizedDescription)"
                    AppDelegate.appendLogLine(
                        "[warn]   ✗ 附加资源被拒 kind=\(e.kind) type=\(e.type.rawValue)"
                        + " 文件=\(e.url.lastPathComponent) → \(error.localizedDescription)"
                    )
                }
            }
            // 配对视频与主图、配方、渲染图同批提交：分两批写会让 iOS
            // 先建一个静态资产、再无处安放视频
            if let videoURL = videoURL {
                do {
                    try request.addResource(
                        with: .pairedVideo, fileURL: videoURL, options: videoOptions)
                    AppDelegate.appendLogLine("[info]   ✓ 配对视频写入成功")
                } catch {
                    failure = "配对视频写入被拒: \(error.localizedDescription)"
                    AppDelegate.appendLogLine(
                        "[error]   ✗ 配对视频写入被拒: \(error.localizedDescription)")
                }
            }
            request.creationDate = creationDate
            newId = request.placeholderForCreatedAsset?.localIdentifier
        } completionHandler: { success, error in
            DispatchQueue.main.async {
                if success, let id = newId {
                    AppDelegate.appendLogLine(
                        "[info] 写入相册成功 id=\(id)"
                        + " 实际写入附加=\(batch.count)/\(attempts[0].count)"
                        + " 无公开槽位=\(skipped.count)"
                        + " 期间报错=\(failure ?? "无")"
                    )
                    result([
                        "id": id,
                        "written": batch.count,
                        "failed": skipped.count,
                        "warning": skipped.isEmpty
                            ? (failure == nil ? nil : failure!)
                            : "\(skipped.joined(separator: "、")) 没有公开写入槽位，只留在备份里",
                        "error": NSNull(),
                    ])
                    return
                }
                let msg = failure
                    ?? error?.localizedDescription
                    ?? "performChanges 返回失败但无错误信息"
                if index + 1 < attempts.count {
                    // 说清楚这轮到底少塞了几个 —— 「舍弃编辑指令类资源」在
                    // 5 级阶梯下已经不准确（有时只舍一份，不是全舍）
                    let shed = attempts[0].count - batch.count
                    AppDelegate.appendLogLine(
                        "[warn] 第\(index + 1)/\(attempts.count)次尝试失败(\(msg))"
                        + "，降级重试（本批少塞 \(shed) 个资源）")
                    attempt(index + 1, lastError: msg)
                } else {
                    AppDelegate.appendLogLine(
                        "[error] \(attempts.count) 级降级用尽仍写入失败: \(msg)")
                    result(["id": NSNull(),
                            "error": "\(attempts.count) 级降级后仍失败：\(msg)"])
                }
            }
        }
    }

    attempt(0, lastError: nil)
}

/// Dart 侧传来的语义类型 → PHAssetResourceType
///
/// 只用编译期校验过的枚举成员
///
/// PHAssetResourceType 里**没有** poster / fullSizePoster 这几个成员
/// （写进去编译器会报错）。`.adjustmentData` / `.adjustmentBasePhoto`
/// 是有的 —— 早先写成 `.adjustment` 被 CI 拦下，误以为整组都没导出，
/// 实际只是名字敲错了。
///
/// ## 槽位真值（真机 SDK + 设备结果，2026-10-20 校正）
///
/// ```text
/// 1 photo      2 video       3 audio        4 alternatePhoto
/// 5 fullSizePhoto           6 fullSizeVideo 7 adjustmentData
/// 8 adjustmentBasePhoto     9 pairedVideo  10 fullSizePairedVideo
/// 11 adjustmentBasePairedVideo
/// ```
///
/// **7 是公开的 `.adjustmentData`，8 才是 `.adjustmentBasePhoto`（基图槽）。**
/// 之前把 7 当成基图槽，才得出「编辑指令一写就坏图」的错误结论。
///
/// ## 哪种组合 iOS 真的收（ProRAW，DNG 当主文件）
///
/// | 写入内容 | 槽位 | 结果 |
/// | --- | --- | --- |
/// | DNG | `.photo` (1) | ✓ |
/// | 当前配方 Adjustments.plist | `.adjustmentData` (7) | ✓ |
/// | 渲染图 FullSizeRender.jpg | `.fullSizePhoto` (5) | ✓ |
/// | 相机 AAE | 无公开创建类型 | 不导入，留备份 |
///
/// 三者**一次性提交**时 iOS 全部接受（oi 仓库用户已在真机确认副本的
/// 滤镜名/强度/RAW 标记/还原再编辑均正常）。早先单独写
/// `.fullSizePhoto` 报 3300，是因为当时主槽位与配方没配对，不是这个槽本身不收。
/// 配方与渲染图必须成对，见 `savePhotoWithExtras` 里的配对检查。
/// 相机 AAE 的资源类型：实测 `rawValue == 16`，公开枚举里没有这个名字
///
/// `PHAssetResourceType(rawValue:)` 是 Swift 为 NS_ENUM 生成的可失败构造器，
/// 遇到未定义的原始值直接返回 nil —— 这就是「16 写不进去」的真正原因，
/// 不是槽位不存在。底层是 NSInteger，用 unsafeBitCast 保留同一个整数值，
/// 语义等价于 Objective-C 的强制转换。
///
/// 若 iOS 侧仍然拒收，`addResource` 会抛 Error 并被上层的 do/catch 接住：
/// 只丢这一份资源，主文件 / 配方 / 渲染图照常写入。
private static func cameraEnvelopeResourceType() -> PHAssetResourceType {
    if let known = PHAssetResourceType(rawValue: 16) { return known }
    return unsafeBitCast(16, to: PHAssetResourceType.self)
}

private static func phAssetResourceType(forRestoreType kind: String) -> PHAssetResourceType? {
    // ## 这里踩过一次「字符串对不上」的坑
    //
    // Dart 侧发的是 restoreType 字符串（`BackupResource.restoreType`），
    // 两边靠字面量对齐，**没有编译期检查**。实验三里 Dart 改成了
    // `"adjustmentData"`，而这个 switch 只认 `"adjustmentPlist"` ——
    // 于是**静默落进 default**，被映射成 `.alternatePhoto`(4)，
    // 实验根本没跑起来，交了一份残缺副本还看不出原因。
    //
    // 所以 default 分支现在必须留痕：非预期值进来要在日志里看得见。
    switch kind {
    case "auto":
        // Dart 侧显式要求「不写这个资源，交回 iOS 自己生成」。
        return nil
    case "cameraEnvelope", "adjustmentEnvelope":
        // 相机内嵌的 .aae 在原图里占 type(16)，公开枚举**没有**这个成员，
        // `PHAssetResourceType(rawValue: 16)` 返回 nil。
        //
        // 但 16 不是猜的：它是对原图 `PHAssetResource.resourceType` 实测
        // 出来的值（类型名无法直接打印，只能读 rawValue）。底层类型是
        // NS_ENUM(NSInteger)，所以用 unsafeBitCast 把同一个整数值还原成
        // 枚举即可，等价于 Objective-C 里写 `(PHAssetResourceType)16`。
        //
        // 为什么以前不写：当时担心「塞错槽 → 整批被拒 → 坏图」。现在
        // `addResource` 的失败是 Swift Error（可 catch，见上方 do/catch），
        // 拒收只会让这一份资源不进副本，配方/渲染图/主文件照常写入。
        //
        // 为什么必须写：**「还原到原始状态」依赖它**。iOS 的还原按钮回到的是
        // 「相机拍摄时的编辑记录」，那条记录就存在 type(16) 的 AAE 里。
        // 只写当前配方（50% 强度）而不写 AAE，副本显示 50%，一点还原就退回
        // 无滤镜彩色 —— 而原片在相册里还原后是相机拍摄时的效果。
        return Self.cameraEnvelopeResourceType()
    case "adjustmentData", "adjustmentPlist":
        // ## 编辑配方 → `.adjustmentData`（rawValue 7）
        //
        // 2026-10-20 更正：这里曾回滚成 `.alternatePhoto`，理由是
        // "公开 API 走不通、四轮实验全坏图"。那个结论是**错的**，
        // 错在两处：把 7 号当成 `.adjustmentBasePhoto` 基图槽
        //（7 其实是公开的 `.adjustmentData`），以及把没有公开创建类型的
        // 相机 AAE 一起塞了进去。
        //
        // oi 仓库的真机结论：主文件 `.photo` + 配方 `.adjustmentData`
        // + 渲染图 `.fullSizePhoto` 三者一次性提交即可，副本在系统相册里
        // 滤镜名、强度、RAW 标记、还原再编辑全部正常。所以配方要写回来。
        return .adjustmentData
    case "pairedVideo":
        return .pairedVideo
    case "fullSizePairedVideo":
        // 渲染静帧的配对视频（原图里 type(10)）。写了 `.fullSizePhoto` 就必须
        // 把它一起写，否则 iOS 拿渲染静帧当主画面、配不上原始视频，实况就没了。
        return .fullSizePairedVideo
    case "fullSizePhoto":
        return .fullSizePhoto
    case "photo":
        return .photo
    case "video":
        return .video
    case "fullSizeVideo":
        return .fullSizeVideo
    case "alternate", "alternatePhoto":
        return .alternatePhoto
    default:
        // 宁可少写一个资源，也不要把语义不明的东西塞进随便一个槽位。
        AppDelegate.appendLogLine(
            "[warn] 未识别的 restoreType=\(kind)，不写入"
            + "（Dart 与 Swift 的字面量可能对不上）")
        return nil
    }
}

// MARK: - 编辑数据变体探测（GAP-R2 最后一轮）

    /// 一轮跑完全部变体，直接给出结论表
    ///
    /// ## 背景：四轮实验全部产出坏图
    ///
    /// ```
    /// 1. 编辑指令 → rawValue(7)                       → 黑图
    /// 2. .aae → .adjustmentData(7)                    → 纯灰白
    /// 3. plist → .adjustmentData(7)，渲染图交回 iOS   → 灰白
    /// 4. 补 [16].aae，副本四槽与原图逐槽一致          → 仍然灰白
    /// ```
    ///
    /// 第 4 轮排除了结构因素。剩下最可能的是 plist 里的字段与新建资产对不上，
    /// 尤其 `adjustmentTimestamp` —— 它记的是原图被编辑那一刻的时间。
    ///
    /// ## 为什么不一轮只试一个变体
    ///
    /// 那样每次都要装包 + 跑验证 + 肉眼判图，四轮下来代价太大。
    /// 这里把每个变体各写一个副本（`probe_` 前缀，测完可一键清理），
    /// 再由 App **自己**判断哪张是真图。
    ///
    /// ## 怎么判断「真图」
    ///
    /// 把 iOS 生成的 `FullSizeRender.jpg` 缩到 5×5，取 25 个采样点的亮度算方差：
    ///
    ///   · 正常照片 → 明暗跨度大，方差上百
    ///   · 灰白 / 纯黑 → 整张一个色调，方差接近 0
    ///
    /// 方差能一眼分开，不用人眼。`requestData` 会回 3302 时按「未生成」处理，
    /// 区别于「生成了但是一张纯色图」——这两件事结论完全相反。
    private func probeAdjustmentVariants(
        call: FlutterMethodCall, result: @escaping FlutterResult
    ) {
        guard let args = call.arguments as? [String: Any],
              let dngPath = args["dngPath"] as? String,
              let plistPath = args["plistPath"] as? String else {
            result(["error": "参数不完整"])
            return
        }
        let tag = args["tag"] as? String ?? "probe"
        guard let plistData = FileManager.default.contents(atPath: plistPath),
              FileManager.default.fileExists(atPath: dngPath) else {
            result(["error": "备份里的文件不在本机，先跑一次备份/下载"])
            return
        }

        // ---- 变体定义：每个都是「在原 plist 上改一处」----
        struct Variant {
            let name: String
            let note: String
            let mutate: ([String: Any]) -> [String: Any]
        }
        let variants: [Variant] = [
            Variant(name: "原样", note: "对照组：不改任何字段",
                    mutate: { $0 }),
            Variant(name: "时间戳改今天", note: "adjustmentTimestamp → 当前时刻",
                    mutate: { m in
                        var m = m
                        m["adjustmentTimestamp"] = Date()
                        return m
                    }),
            Variant(name: "基图版本 1", note: "adjustmentBaseVersion 0 → 1",
                    mutate: { m in
                        var m = m
                        m["adjustmentBaseVersion"] = 1
                        return m
                    }),
            Variant(name: "时间戳+版本", note: "两处一起改",
                    mutate: { m in
                        var m = m
                        m["adjustmentTimestamp"] = Date()
                        m["adjustmentBaseVersion"] = 1
                        return m
                    }),
            Variant(name: "渲染类型 0", note: "adjustmentRenderTypes → 0",
                    mutate: { m in
                        var m = m
                        m["adjustmentRenderTypes"] = 0
                        return m
                    }),
        ]

        guard let base = (try? PropertyListSerialization.propertyList(
            from: plistData, options: [], format: nil)) as? [String: Any] else {
            result(["error": "plist 解析失败，不是合法的 property list"])
            return
        }

        var rows: [[String: Any]] = []
        var vi = 0

        func runNext() {
            guard vi < variants.count else {
                DispatchQueue.main.async {
                    result(["variants": rows, "total": variants.count])
                }
                return
            }
            let v = variants[vi]
            vi += 1

            guard var data = try? PropertyListSerialization.data(
                fromPropertyList: v.mutate(base),
                format: .xml,
                options: 0
            ) else {
                rows.append([
                    "name": v.name, "note": v.note,
                    "status": "序列化失败", "variance": -1, "bytes": 0,
                ])
                runNext()
                return
            }

            let name = "probe_\(tag)_\(vi)_\(v.name.replacingOccurrences(of: " ", with: ""))"
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(name).plist")
            do {
                try data.write(to: tmp, options: .atomic)
            } catch {
                rows.append([
                    "name": v.name, "note": v.note,
                    "status": "落盘失败", "variance": -1, "bytes": 0,
                ])
                runNext()
                return
            }

            let creationDate = Date(timeIntervalSince1970: (args["created"] as? Double) ?? 0)
            var placeholderID: String = ""
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = creationDate
                request.addResource(with: .photo, fileURL: URL(fileURLWithPath: dngPath),
                                    options: nil)
                request.addResource(with: .adjustmentData, fileURL: tmp, options: nil)
                // `placeholderForCreatedAsset` 是**可空**的，不能直接取成员
                if let placeholder = request.placeholderForCreatedAsset {
                    placeholderID = placeholder.localIdentifier
                }
            }, completionHandler: { success, error in
                guard success, !placeholderID.isEmpty else {
                    rows.append([
                        "name": v.name, "note": v.note,
                        "status": "写入失败: \(error?.localizedDescription ?? "未知")",
                        "variance": -1, "bytes": 0,
                    ])
                    runNext()
                    return
                }
                // iOS 生成派生图是异步的，先给它时间
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                    Self.judgeRebuilt(
                        assetId: placeholderID, name: v.name, note: v.note,
                        rows: { row in
                            rows.append(row)
                            runNext()
                        })
                }
            })
        }

        AppDelegate.appendLogLine(
            "[info] 开始探测编辑数据变体 tag=\(tag) 共 \(variants.count) 组")
        runNext()
    }

    /// 读某个副本 iOS 自己生成的渲染图，用亮度方差判「真图 / 纯色图」
    private static func judgeRebuilt(
        assetId: String, name: String, note: String,
        // 必须 @escaping：它会被传进 requestData 的异步回调里，
        // 默认的 non-escaping 逃不出去（CI 报 escaping closure captures
        // non-escaping parameter）。
        rows: @escaping ([String: Any]) -> Void
    ) {
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
        guard let asset = fetch.firstObject,
              let render = PHAssetResource.assetResources(for: asset)
                .first(where: { $0.type == .fullSizePhoto }) else {
            rows([
                "name": name, "note": note,
                "status": "副本里没有 fullSizePhoto 渲染图", "variance": -1,
            ])
            return
        }
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        // ⚠ `requestData` 的 completionHandler **只收一个参数**（Error?），
        // 数据是从 dataReceivedHandler 逐块送来的 —— 我一开始写成
        // `{ error, data in }` 被 CI 当场抓住。
        var buf = Data()
        PHAssetResourceManager.default().requestData(
            for: render, options: opts,
            dataReceivedHandler: { chunk in
                buf.append(chunk)
            },
            completionHandler: { error in
                if let error = error {
                    rows([
                        "name": name, "note": note,
                        "status": "读不到渲染图: \(error.localizedDescription)",
                        "variance": -1,
                    ])
                    return
                }
                if buf.isEmpty {
                    rows([
                        "name": name, "note": note,
                        "status": "渲染图为空（iOS 还没生成）", "variance": -1,
                    ])
                    return
                }
                let v = Self.brightnessVariance(buf)
                rows([
                    "name": name, "note": note,
                    "bytes": buf.count,
                    "variance": v ?? -1,
                    "status": v == nil ? "解码失败"
                        : (v! < 60 ? "**纯色图（重建失败）**" : "正常图像"),
                ])
            }
        )
    }

    /// 把图片缩到 5×5，算 25 个采样点的亮度方差
    ///
    /// 正常照片明暗跨度大，方差上百；灰白或纯黑整张一个色调，方差接近 0。
    /// 阈值 60 是经验值：真实照片即使很平也不会低于这个数。
    private static func brightnessVariance(_ data: Data) -> Double? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let n = 5
        guard let ctx = CGContext(
            data: nil, width: n, height: n, bitsPerComponent: 8,
            bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        guard let base = ctx.data else { return nil }
        let buf = base.bindMemory(to: UInt8.self, capacity: n * n * 4)
        var lums: [Double] = []
        for i in 0..<(n * n) {
            let r = Double(buf[i * 4]), g = Double(buf[i * 4 + 1]), b = Double(buf[i * 4 + 2])
            lums.append(0.299 * r + 0.587 * g + 0.114 * b)
        }
        let mean = lums.reduce(0, +) / Double(lums.count)
        let varSum = lums.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }
        return varSum / Double(lums.count)
    }

// MARK: - 缩略图与照片详情（全量信息 + 资源真实字节）

    /// 批量取缩略图（base64 JPEG）
    ///
    /// 「选择要备份的照片」页必须有缩略图：只有文件名和时间的话，面对几千张
    /// 根本没法选（用户实测反馈）。这里一次拿一批，Dart 侧按 60 个一批调用。
    ///
    /// ## 为什么第一次回调就返回
    /// `requestImage` 可能先给一张降质图（degraded）再给最终图。等最终图更清晰，
    /// 但对 iCloud 未下载的资产可能要好几秒 —— 缩略图要的是"立刻看到"，
    /// 降质图足够分辨是哪张照片。
    ///
    /// ## 为什么要超时兜底
    /// iCloud 资产在无网络时可能长时间不回调。若一直等 pending 归零，
    /// 整批缩略图会永久挂起；8 秒后把已经拿到的先交回去。
    private func getAssetThumbnails(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let ids = args["localIdentifiers"] as? [String], !ids.isEmpty else {
            result(["items": []])
            return
        }
        // 通道传过来的数字一律是 NSNumber，不是 Dart 的 num
        let side = (args["size"] as? NSNumber)?.doubleValue ?? 160
        let quality = (args["quality"] as? NSNumber)?.doubleValue ?? 0.6

        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var assets: [PHAsset] = []
        fetch.enumerateObjects { asset, _, _ in assets.append(asset) }
        if assets.isEmpty {
            result(["items": []])
            return
        }

        let options = PHImageRequestOptions()
        options.isSynchronous = false
        // 注意是 `.fastFormat` 而不是 `.fast`：PHImageRequestOptionsDeliveryMode
        // 只有 opportunistic / highQualityFormat / fastFormat 三种，
        // resizeMode 才叫 .fast。写错一个词就是整包编译不过（已踩）。
        options.deliveryMode = .fastFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true

        let target = CGSize(width: side, height: side)
        let lock = NSLock()
        var items: [[String: Any]] = []
        var pending = assets.count
        var finished = false

        func finishOne() {
            lock.lock()
            pending -= 1
            let remaining = pending
            let already = finished
            if remaining == 0 { finished = true }
            let payload = items
            lock.unlock()
            if remaining == 0 && !already {
                DispatchQueue.main.async { result(["items": payload]) }
            }
        }

        for asset in assets {
            var delivered = false
            PHImageManager.default().requestImage(
                for: asset, targetSize: target, contentMode: .aspectFill, options: options
            ) { image, _ in
                lock.lock()
                let repeated = delivered
                delivered = true
                if !repeated, let image = image,
                   let data = image.jpegData(compressionQuality: quality) {
                    items.append([
                        "id": asset.localIdentifier,
                        "base64": data.base64EncodedString(),
                    ])
                }
                lock.unlock()
                if !repeated { finishOne() }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            lock.lock()
            let already = finished
            if !already { finished = true }
            let payload = items
            lock.unlock()
            if !already { result(["items": payload]) }
        }
    }

    /// 读取一个资产的**全部**原生信息，供「照片详情」窗口展示。
    /// ## 为什么不能直接复用导出诊断里的 resources
    ///
    /// 那份明细的 `fileSize` 恒为 0 —— `PHAssetResource` 没有公开的文件大小
    /// 属性，之前试过 KVC 取 `fileSize`，key 不存在时抛 Objective-C 异常直接
    /// 闪退。于是详情页长期显示「0 字节」，看着像资源是空的，
    /// 其实**从来没读过内容**。要真正读出照片信息只能自己读一遍。
    ///
    /// 这里对每个资源跑一次 `requestData(for:)`：
    ///   · 字节数（流式累加，不把大文件整个塞内存）
    ///   · SHA256（同一次读取顺带算掉，不额外再读一遍）
    ///   · 小资源的十六进制 + base64 —— 编辑指令是 Apple 私有二进制，
    ///     不把字节摊开就永远只能看到一个「0 字节」，无从判断信息读到了没有
    ///
    /// ## 为什么顺序读而不是并发
    ///
    /// 一个 ProRAW 资产是 70MB DNG + 8MB 渲染图 + 编辑指令。并发读快一点，
    /// 但要处理回调顺序、共享状态同步、单个资源失败不牵连其他…
    /// 收益抵不上风险。详情页是人主动点开的，等几秒可以接受。
    /// 读取单个资产的「状态摘要」—— 恢复完立刻回读用
    ///
    /// 恢复出来的副本拿不到原始 `localIdentifier`（记录里存的是已删除原图的 ID），
    /// 所以「恢复后到底是什么状态」过去只能靠人眼看相册。这里给一个轻量接口：
    /// 只读 subtype / photoLive / playbackVariation / hasAdjustments / 资源类型，
    /// **不读资源内容**（不像 getAssetFullInfo 那样把每个资源都跑一遍 requestData）。
    ///
    /// 五个状态的判定（`photoLive` 与 `playbackVariation` 组合）：
    ///   true  + 0     → 普通实况
    ///   true  + 1/2/3 → 循环 / 来回 / 长曝光
    ///   false + 0     → 静态照片（含「关闭实况」降级后的结果）
    private func getAssetState(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let localIdentifier = args["localIdentifier"] as? String,
              !localIdentifier.isEmpty else {
            result(["error": "参数不完整"])
            return
        }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetch.firstObject else {
            result(["error": "找不到该资产"])
            return
        }
        let resources = PHAssetResource.assetResources(for: asset)
        result([
            "subtypeRawValue": (Self.subtypeInfo(asset)["rawValue"] as? Int) ?? 0,
            "isLivePhoto": asset.mediaSubtypes.contains(.photoLive),
            "playbackVariation": Self.playbackVariationRaw(asset),
            "hasAdjustments": asset.hasAdjustments,
            // 资源类型清单：判断「视频/配方/渲染图有没有写进去」最直接的证据
            "resourceTypes": resources.map { Int($0.type.rawValue) },
        ])
    }

    private func getAssetFullInfo(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let localIdentifier = args["localIdentifier"] as? String else {
            result(["error": "参数不完整"])
            return
        }
        // NSNumber，不是 Dart 的 num —— 参数从 Flutter 通道过来一律是 NSNumber
        let hexLimit = (args["hexLimit"] as? NSNumber)?.intValue ?? 512
        // 超过这个大小就不往通道里塞内容了（通道不是传文件的通道）
        let inlineLimit = (args["inlineLimit"] as? NSNumber)?.intValue ?? 65536

        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetch.firstObject else {
            result(["error": "找不到该资产，可能已从相册删除"])
            return
        }

        let resources = PHAssetResource.assetResources(for: asset)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true

        var rows: [[String: Any]] = []
        var index = 0

        func readNext() {
            guard index < resources.count else {
                // escaping 闭包里引用实例方法必须显式 self（局部函数也算闭包）
                self.readEditingInfo(asset) { editing in
                    let out: [String: Any] = [
                        "localIdentifier": asset.localIdentifier,
                        "creationDate": asset.creationDate?.timeIntervalSince1970 ?? 0,
                        "modificationDate": asset.modificationDate?.timeIntervalSince1970 ?? 0,
                        "pixelWidth": asset.pixelWidth,
                        "pixelHeight": asset.pixelHeight,
                        "mediaType": self.mediaTypeString(asset.mediaType),
                        "duration": asset.duration,
                        "isFavorite": asset.isFavorite,
                        "isHidden": asset.isHidden,
                        // PHAsset 没有 originalFilename 这个属性（KVC 取不到，
                        // 详情页于是长期显示「（无）」）。真正公开的出处是
                        // PHAssetResource.originalFilename —— 用主资源那份。
                        "originalFilename": resources.first?.originalFilename ?? "",
                        "subtypes": (Self.subtypeInfo(asset)["names"] as? [String]) ?? [],
                        "subtypeRawValue": (Self.subtypeInfo(asset)["rawValue"] as? Int) ?? 0,
                        // 实况播放效果（公开属性）：0=无/默认 1=循环 2=来回 3=长曝光。
                        // 与 subtype 的 photoLive 位组合才能定性五种状态：
                        //   live=true  + 0        → 普通实况
                        //   live=true  + 1/2/3    → 循环 / 来回 / 长曝光
                        //   live=false + 有配对视频 → 关闭实况
                        "playbackVariation": Self.playbackVariationRaw(asset),
                        "hasAdjustments": asset.hasAdjustments,
                        "hasLocation": asset.location != nil,
                        "latitude": asset.location?.coordinate.latitude ?? 0,
                        "longitude": asset.location?.coordinate.longitude ?? 0,
                        // 同 getAssetDiagnostics：PHAsset 没有 formatDescriptions，
                        // 恒为空值不该冒充「没有格式信息」。
                        "formatDescriptionsUnsupported": true,
                        "resourceCount": resources.count,
                        "resources": rows,
                        "editing": editing,
                    ]
                    DispatchQueue.main.async { result(out) }
                }
                return
            }

            let r = resources[index]
            index += 1
            var hasher = SHA256()
            var total = 0
            var head = Data() // 只保留前 inlineLimit 字节

            PHAssetResourceManager.default().requestData(
                for: r,
                options: options,
                dataReceivedHandler: { data in
                    hasher.update(data: data)
                    total += data.count
                    if head.count < inlineLimit {
                        head.append(data.prefix(inlineLimit - head.count))
                    }
                },
                completionHandler: { error in
                    var row: [String: Any] = [
                        "index": index - 1,
                        "typeRawValue": Int(r.type.rawValue),
                        "typeName": Self.resourceTypeName(r.type.rawValue),
                        "uti": r.uniformTypeIdentifier,
                        "filename": r.originalFilename,
                        "bytes": total,
                        "sha256": hasher.finalize()
                            .map { String(format: "%02x", $0) }.joined(),
                        "error": error?.localizedDescription ?? "",
                    ]
                    if head.count > 0 {
                        row["hex"] = Self.hexDump(head, limit: hexLimit)
                        row["base64"] = head.base64EncodedString()
                        row["inlineTruncated"] = total > head.count
                    }
                    rows.append(row)
                    readNext()
                }
            )
        }

        readNext()
    }

    /// 取编辑（滤镜/风格）信息：iOS 自己的 `adjustmentData`
    ///
    /// 实测这张 ProRAW **回调成功但 `adjustmentData` 为 nil**，尽管资源里明明
    /// 挂着 `Adjustments.plist` 与 `.aae` 两个编辑类文件。所以这个字段为 nil
    /// 本身不代表「没有编辑」——详情页要把两者分开列，别混为一谈。
    private func readEditingInfo(_ asset: PHAsset, completion: @escaping ([String: Any]) -> Void) {
        asset.requestContentEditingInput(
            with: PHContentEditingInputRequestOptions()
        ) { input, _ in
            var out: [String: Any] = [
                "renderedBytes": Self.fileSize(at: input?.fullSizeImageURL),
                "hasAdjustmentData": false,
            ]
            if let adj = input?.adjustmentData {
                var h = SHA256()
                h.update(data: adj.data)
                out["hasAdjustmentData"] = true
                out["adjustmentBytes"] = adj.data.count
                out["adjustmentSha256"] = h.finalize()
                    .map { String(format: "%02x", $0) }.joined()
                out["adjustmentFormat"] = adj.formatIdentifier
                out["adjustmentVersion"] = adj.formatVersion
            }
            DispatchQueue.main.async { completion(out) }
        }
    }

    /// 把字节摊成可读的十六进制
    ///
    /// 每行 16 字节、行首带偏移量、右侧附 ASCII —— 没有偏移量就没法对照
    /// 二进制结构逐段看，ASCII 列则能一眼看出里面有没有可读字符串。
    private static func hexDump(_ data: Data, limit: Int) -> String {
        let bytes = [UInt8](data)
        let n = min(bytes.count, limit)
        var out = ""
        var i = 0
        while i < n {
            let end = min(i + 16, n)
            out += String(format: "%08x  ", i)
            var line = ""
            for j in i..<end { line += String(format: "%02x ", bytes[j]) }
            while line.count < 16 * 3 { line += " " }
            var ascii = ""
            for j in i..<end {
                let b = bytes[j]
                if b >= 0x20 && b < 0x7f {
                    ascii.append(Character(UnicodeScalar(b) ?? UnicodeScalar(63)))
                } else {
                    ascii.append(".")
                }
            }
            out += line + " |" + ascii + "|\n"
            i = end
        }
        if bytes.count > limit {
            out += "…（共 \(bytes.count) 字节，仅显示前 \(limit)）"
        }
        return out
    }

    /// 文件字节数；拿不到就 0（不猜、不报错）
    private static func fileSize(at url: URL?) -> Int {
        guard let url = url else { return 0 }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }

// MARK: - 分析资产的编辑信息

    /// 分析某个资产的**编辑（滤镜/风格）状态**，供 Dart 侧展示与比对。
    ///
    /// ## 能拿到什么
    ///
    /// 通过 `PHContentEditingInput` 可以取到：
    ///   · `adjustmentData` —— iOS 自己的编辑指令（`PHAdjustmentData`，字节在
    ///     `.data` 上），能算字节数与 SHA256；
    ///   · `fullSizeImageURL` —— iOS 当前渲染出的成片；
    ///   · 渲染成片的字节数（`fullSizeImageURL` 指向的那个文件）。
    ///
    /// ## 滤镜名是**能**读出来的（此前这里写「读不出来」是错的）
    ///
    /// `adjustmentData.data` 是 **裸 DEFLATE**（没有 zlib 头，必须
    /// `ZLibDecoder(raw: true)` 才解得开），解出来是 UTF-8 JSON：
    /// `{"formatVersion":1,"adjustments":[{"identifier":"Effect",
    ///   "settings":{"effectName":"3DVivid","effectIntensity":0.5}}]}`。
    /// 解码与 effectName→中文名 的映射在 Dart 侧（`PhotoFilterInfo`）。
    /// 当初判成「232 字节高熵私有二进制」，是因为按 zlib 去解 —— 头一个字节
    /// 0x6D 的低 3 位就是裸 DEFLATE 的 BTYPE 标记，不是 magic。
    ///
    /// ## 判断「有没有编辑」用 PHAsset.hasAdjustments
    ///
    /// `contentEditingInput.adjustmentData` 在 ProRAW 上可能为 nil（即使已编辑），
    /// 拿它当判据会把已编辑的照片认成没编辑。
    ///
    /// ## 注意：可能不回调
    ///
    /// `requestContentEditingInput` 在需要用户交互时可能既不回调也不报错，
    /// 所以这里必须带超时兜底，否则调用方会一直等下去。
    private func analyzeAssetEditing(
        call: FlutterMethodCall, result: @escaping FlutterResult
    ) {
        guard let args = call.arguments as? [String: Any],
              let localIdentifier = args["localIdentifier"] as? String else {
            result(nil)
            return
        }

        PHPhotoLibrary.requestAuthorization { status in
            guard self.isPhotoLibraryAccessGranted(status) else {
                DispatchQueue.main.async { result(nil) }
                return
            }
            let fetchResult = PHAsset.fetchAssets(
                withLocalIdentifiers: [localIdentifier], options: nil)
            guard let asset = fetchResult.firstObject else {
                DispatchQueue.main.async { result(nil) }
                return
            }

            let resources = PHAssetResource.assetResources(for: asset)

            // 相册里挂着的编辑类资源（只列元数据，不读内容，很快）
            let adjResources: [[String: Any]] = resources.compactMap { r in
                let u = r.uniformTypeIdentifier.lowercased()
                guard u.contains("adjustment") || u.contains("property-list") else {
                    return nil
                }
                return [
                    "typeRawValue": Int(r.type.rawValue),
                    "typeName": Self.resourceTypeName(r.type.rawValue),
                    "uti": r.uniformTypeIdentifier,
                    "filename": r.originalFilename,
                ] as [String: Any]
            }

            var sent = false
            var answered = false
            let send: ([String: Any]) -> Void = { payload in
                guard !sent else { return }
                sent = true
                DispatchQueue.main.async { result(payload) }
            }

            // `with:` 不能省：闭包参数前有默认参数时尾随闭包语法仍要求显式标签
            asset.requestContentEditingInput(
                with: PHContentEditingInputRequestOptions()
            ) { input, _ in
                answered = true

                // 注意类型：input.adjustmentData 是 **PHAdjustmentData**，
                // 不是 Data，真正的字节在它的 .data 上。
                var adjBytes = 0
                var adjSha = ""
                var adjFormat = ""
                var adjVersion = ""
                if let adj = input?.adjustmentData {
                    adjBytes = adj.data.count
                    var h = SHA256()
                    h.update(data: adj.data)
                    adjSha = h.finalize()
                        .map { String(format: "%02x", $0) }.joined()
                    // PHAdjustmentData 只有这四个成员：
                    // data / formatIdentifier / formatVersion / adjustmentTimestamp。
                    // 注意它**没有** exportedUniformTypeIdentifier，别写上去。
                    adjFormat = adj.formatIdentifier
                    adjVersion = adj.formatVersion
                }

                let fsURL = input?.fullSizeImageURL
                var renderBytes = 0
                if let u = fsURL,
                   let attrs = try? FileManager.default.attributesOfItem(atPath: u.path) {
                    renderBytes = (attrs[.size] as? NSNumber)?.intValue ?? 0
                }

                send([
                    "assetId": asset.localIdentifier,
                    // 权威判据是 PHAsset.hasAdjustments（公开属性）。
                    // 以前用「资源里有配方 || adjustmentData 非空」推，ProRAW 上
                    // adjustmentData 恒 nil，会漏判。
                    "hasAdjustments": asset.hasAdjustments,
                    "adjustmentResourceCount": adjResources.count,
                    "adjustmentResources": adjResources,
                    "contentAdjustmentBytes": adjBytes,
                    "contentAdjustmentSha256": adjSha,
                    "contentAdjustmentFormat": adjFormat,
                    "contentAdjustmentFormatVersion": adjVersion,
                                        // 刻意不取「能否继续编辑」：该概念属于 PHAsset
                                        // .canPerformEditingOperation，不在 PHContentEditingInput 上。
                                        // 已因猜错成员名连续两次 CI 失败，不再猜。
                                        "renderedImagePath": fsURL?.path ?? "",
                    "renderedImageBytes": renderBytes,
                    "resourceCount": resources.count,
                ])
            }

            // 超时兜底：这个 API 不回调时不能让调用方干等
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                if !answered {
                    AppDelegate.appendLogLine(
                        "[warn] analyzeAssetEditing 超时: requestContentEditingInput 未回调"
                        + " 资产=\(localIdentifier)")
                    send([
                        "assetId": asset.localIdentifier,
                        "hasAdjustments": asset.hasAdjustments,
                        "adjustmentResourceCount": adjResources.count,
                        "adjustmentResources": adjResources,
                        "contentAdjustmentBytes": 0,
                        "contentAdjustmentSha256": "",
                        "contentAdjustmentFormat": "",
                        "contentAdjustmentFormatVersion": "",
                        "renderedImagePath": "",
                        "renderedImageBytes": 0,
                        "resourceCount": resources.count,
                        "timedOut": true,
                    ])
                }
            }
        }
    }

    // MARK: - 扫描相册里已经用过的滤镜

    /// 把所有「已编辑」资产的配方原始字节回传，由 Dart 侧解出滤镜名与强度。
    ///
    /// ## 为什么解码不放在原生
    /// 配方是 裸 DEFLATE（无 zlib 头）→ UTF-8 JSON。Dart 侧已经有
    /// `PhotoFilterInfo`：解压、结构校验、effectName → 中文名的实测映射、
    /// 跨副本比对的签名归一化都在那里。在 Swift 里再实现一遍，既多一条
    /// 「Compression API 名称靠猜就编不过」的风险，也容易出现两张表漂移。
    /// **原生只负责把字节读出来。**
    ///
    /// ## 为什么先筛 hasAdjustments
    /// `PHAsset.hasAdjustments` 是同步属性，读它不碰磁盘，全库几千张也能立刻
    /// 筛完；剩下的才去读资源字节（每个配方 1~2 KB）。
    ///
    /// ## 上限
    /// 通道不是传文件的通道，所以总字节 / 单资源字节 / 资产数都设上限，
    /// 超了就标 `truncated`，让 Dart 侧如实说「只扫了一部分」。
    private func scanUsedEffects(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        let maxEdited = (args["maxEditedAssets"] as? NSNumber)?.intValue ?? 3000
        let maxBytesPer = (args["maxBytesPerResource"] as? NSNumber)?.intValue ?? 262144
        let maxTotalBytes = (args["maxTotalBytes"] as? NSNumber)?.intValue ?? 2097152

        PHPhotoLibrary.requestAuthorization { status in
            guard self.isPhotoLibraryAccessGranted(status) else {
                DispatchQueue.main.async { result(["error": "没有相册访问权限"]) }
                return
            }

            let fetchOptions = PHFetchOptions()
            fetchOptions.sortDescriptors = [
                NSSortDescriptor(key: "creationDate", ascending: false)
            ]
            let fetch = PHAsset.fetchAssets(with: fetchOptions)
            let totalAssets = fetch.count

            var edited: [PHAsset] = []
            fetch.enumerateObjects { asset, _, stop in
                if asset.hasAdjustments {
                    edited.append(asset)
                    if edited.count >= maxEdited { stop.pointee = true }
                }
            }

            // 拍平成「资产 × 配方资源」的作业表：只保留一层递归，
            // 避免嵌套局部函数在 escaping 闭包里捕获自身那种麻烦。
            var jobs: [(asset: PHAsset, resource: PHAssetResource)] = []
            for asset in edited {
                let resources = PHAssetResource.assetResources(for: asset)
                for r in resources {
                    let u = r.uniformTypeIdentifier.lowercased()
                    let isRecipe = u.contains("adjustment")
                        || u.contains("property-list")
                        || r.originalFilename.lowercased().hasSuffix(".aae")
                    if isRecipe { jobs.append((asset, r)) }
                }
            }

            let lock = NSLock()
            var samples: [[String: Any]] = []
            var totalBytes = 0
            var sent = false
            var truncated = jobs.count > 6000
            if truncated { jobs = Array(jobs.prefix(6000)) }

            let send: (Bool) -> Void = { timedOut in
                lock.lock()
                let already = sent
                if !already { sent = true }
                let payload = samples
                let bytes = totalBytes
                lock.unlock()
                guard !already else { return }
                DispatchQueue.main.async {
                    result([
                        "scannedAssets": totalAssets,
                        "editedAssets": edited.count,
                        "recipeResources": jobs.count,
                        "readResources": payload.count,
                        "totalBytes": bytes,
                        "truncated": truncated,
                        "timedOut": timedOut,
                        "samples": payload,
                    ])
                }
            }

            var index = 0
            func readNext() {
                // 总量超上限就停：继续读只会让通道里塞更多用不上的字节
                if totalBytes >= maxTotalBytes {
                    truncated = true
                    send(false)
                    return
                }
                guard index < jobs.count else {
                    send(false)
                    return
                }
                let job = jobs[index]
                index += 1

                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true
                var buf = Data()
                var cut = false

                PHAssetResourceManager.default().requestData(
                    for: job.resource,
                    options: options,
                    dataReceivedHandler: { chunk in
                        if buf.count >= maxBytesPer {
                            cut = true
                            return
                        }
                        let room = maxBytesPer - buf.count
                        if chunk.count > room {
                            buf.append(chunk.prefix(room))
                            cut = true
                        } else {
                            buf.append(chunk)
                        }
                    },
                    completionHandler: { error in
                        lock.lock()
                        totalBytes += buf.count
                        samples.append([
                            "assetId": job.asset.localIdentifier,
                            "creationDate":
                                job.asset.creationDate?.timeIntervalSince1970 ?? 0,
                            "filename": job.resource.originalFilename,
                            "uti": job.resource.uniformTypeIdentifier,
                            "typeRawValue": Int(job.resource.type.rawValue),
                            "bytes": buf.count,
                            "truncated": cut,
                            // 前 24 字节的十六进制：解压失败时这是唯一线索
                            // —— 能立刻看出是 bplist00 / PK / 其它容器，
                            // 而不是只有一个「不是裸 DEFLATE」的结论。
                            "headHex": buf.prefix(24)
                                .map { String(format: "%02x", $0) }
                                .joined(separator: " "),
                            "base64": buf.base64EncodedString(),
                            "error": error?.localizedDescription ?? "",
                        ])
                        lock.unlock()
                        readNext()
                    }
                )
            }

            // 单个 iCloud 资源可能长时间不回调：给整个扫描一个兜底，
            // 到点把已经读到的先交回去，并明确标 timedOut。
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
                send(true)
            }
            readNext()
        }
    }

    // MARK: - 往返验证：清理验证副本

/// 删除指定的资产（仅用于清理「往返验证」创建的副本）
///
/// ## 安全约束
/// 这是**删除相册照片**的能力，风险最高，因此刻意做成最窄的口子：
///   · 必须显式传 confirm=true 才执行，否则直接拒绝
///   · 只删调用方给出的 ID 列表，不做任何"顺便清理"
///   · 删完回传每个 ID 的成功/失败，让 UI 如实展示
///
/// 调用方（VerifyManager）只会传入本次验证自己创建、且记录在
/// restoredAssetIds 里的 ID —— 绝不涉及用户原有照片。
private func deleteAssets(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
          args["confirm"] as? Bool == true else {
        result(["error": "必须显式确认（confirm=true）才会执行删除"])
        return
    }
    let ids = args["localIdentifiers"] as? [String] ?? []
    // 空列表直接拒绝：避免"删了 0 个"被误当成成功
    guard !ids.isEmpty else {
        result(["error": "没有要删除的资产 ID"])
        return
    }

    PHPhotoLibrary.requestAuthorization { status in
        guard self.isPhotoLibraryAccessGranted(status) else {
            DispatchQueue.main.async { result(["error": "没有相册访问权限"]) }
            return
        }
        var ok = 0
        var failed = 0
        // 逐个删：PHPhotoLibrary 的 performChanges 不支持按 ID 批量删
        for id in ids {
            let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
            guard let asset = fetch.firstObject else {
                failed += 1
                continue
            }
            var done = false
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.deleteAssets([asset] as NSArray)
            }, completionHandler: { success, _ in
                if success { ok += 1 } else { failed += 1 }
                done = true
            })
            // performChanges 是异步的，这里等它完成再进行下一个，
            // 避免并发 performChanges 造成不确定行为
            let deadline = Date().addingTimeInterval(10)
            while !done && Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
        }
        DispatchQueue.main.async {
            result(["deleted": ok, "failed": failed])
        }
    }
}

// MARK: - 往返验证：读取原图资源的哈希

/// 读取某个资产**当前**各资源的字节哈希（不写入任何东西）
///
/// 这是「往返验证」的关键：恢复导入相册后，拿副本的资源哈希与原图比对，
/// 就能回答「恢复出来的 == 源文件吗」——包括 iOS 导入时是否重新编码、
/// 是否剥离 EXIF 这类只有真正走一遍才能发现的问题。
///
/// 只读，不产生任何副作用（不导入、不修改相册）。
private func hashAssetResources(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
          let localIdentifier = args["localIdentifier"] as? String else {
        result(nil)
        return
    }
    let preferVideo = args["preferVideo"] as? Bool ?? false

    PHPhotoLibrary.requestAuthorization { status in
        guard self.isPhotoLibraryAccessGranted(status) else {
            DispatchQueue.main.async { result(nil) }
            return
        }
        let fetchResult = PHAsset.fetchAssets(
            withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetchResult.firstObject else {
            DispatchQueue.main.async { result(nil) }
            return
        }
        let resources = PHAssetResource.assetResources(for: asset)

        // 槽位选择**必须与备份时选主文件的规则完全一致**
        //
        // 旧实现在这里另写了一套「fullSizePhoto → photo → alternatePhoto → …」
        // 的优先级。ProRAW 的 photo 槽装的是 DNG，于是它会选中 DNG 算哈希，
        // 而备份出去的主文件是渲染图 JPEG —— 拿 DNG 的哈希去比 JPEG，
        // 无论恢复做得多好都会判成不一致。验证基准本身就是错的。
        //
        // 现在统一走 pickPrimaryResource：UTI 判定为 RAW 的资源当基准。
        let classified: [(resource: PHAssetResource, role: String)] = resources.compactMap {
            guard let role = Self.classifyResource($0) else { return nil }
            return (resource: $0, role: role)
        }
        let picked = Self.pickPrimaryResource(
            classified, rawResourceCount: resources.count,
            // 实况照片、人像模式、任何被编辑过的资产都要以原图当主文件，
            // 否则渲染图占了主槽位、配方与渲染图凑不成对
            preferOriginal: asset.mediaSubtypes.contains(.photoLive)
                || asset.hasAdjustments)

        let target: PHAssetResource?
        if preferVideo {
            target = resources.first(where: {
                $0.type == .pairedVideo || $0.type == .fullSizePairedVideo
            })
        } else {
            target = picked.primary
        }
        guard let resource = target else {
            AppDelegate.appendLogLine(
                "[warn] 算哈希时找不到目标资源 preferVideo=\(preferVideo)"
                + " 资源数=\(resources.count) 资产=\(localIdentifier)")
            DispatchQueue.main.async { result(nil) }
            return
        }

        // ---- 诊断：原图/副本的槽位构成，一并回传 ----
        // 往返验证最想回答的是「恢复出来的结构 == 原图的结构吗」，
        // 光有一个 sha256 答不了这个问题，必须把每个资源的槽位都列出来。
        let detailRows: [[String: Any]] = classified.enumerated().map { i, item in
            [
                "index": i,
                "typeRawValue": Int(item.resource.type.rawValue),
                "typeName": Self.resourceTypeName(item.resource.type.rawValue),
                "uti": item.resource.uniformTypeIdentifier,
                "filename": item.resource.originalFilename,
                "role": item.role,
                "isHashTarget": item.resource === resource,
            ] as [String: Any]
        }
        AppDelegate.appendLogLine(
            "[info] 算哈希 preferVideo=\(preferVideo)"
            + " 目标=\(resource.originalFilename)"
            + " uti=\(resource.uniformTypeIdentifier)"
            + " type(\(resource.type.rawValue))"
            + " 槽位构成=\(classified.map { "\($0.resource.type.rawValue):\($0.resource.originalFilename)" }.joined(separator: ", "))"
        )

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        var hasher = SHA256()
        var total = 0
        var failed = false
        PHAssetResourceManager.default().requestData(
            for: resource,
            options: options,
            dataReceivedHandler: { data in
                hasher.update(data: data)
                total += data.count
            },
            completionHandler: { error in
                if let error = error {
                    print("PhotoBackup: 读取资源哈希失败: \(error)")
                    failed = true
                }
                DispatchQueue.main.async {
                    if failed {
                        result(nil)
                        return
                    }
                    let hex = hasher.finalize()
                        .map { String(format: "%02x", $0) }.joined()
                    AppDelegate.appendLogLine(
                        "[info] 哈希完成 \(String(hex.prefix(16)))… \(total) 字节"
                        + " 源=\(resource.originalFilename)")
                    result([
                        "sha256": hex,
                        "bytes": total,
                        "uti": resource.uniformTypeIdentifier,
                        "filename": resource.originalFilename,
                        "resourceCount": resources.count,
                        "resourceSummary": Self.resourceSummary(asset),
                        "resources": detailRows,
                    ])
                }
            }
        )
    }
}

// MARK: - 导出照片

    private func exportPhotoAsset(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let localIdentifier = args["localIdentifier"] as? String,
              let targetPath = args["targetPath"] as? String else {
            result(false)
            return
        }

        let isNetworkAccessAllowed = args["isNetworkAccessAllowed"] as? Bool ?? true

        let fetchResult = PHAsset.fetchAssets(
            withLocalIdentifiers: [localIdentifier],
            options: nil
        )

        guard let asset = fetchResult.firstObject else {
            result(false)
            return
        }

        // 直接写资源原始字节：requestImageDataAndOrientation 拿到的是解码后的数据，
        // 再写死 .jpg 会让 HEIC/RAW 变成「内容与扩展名不符」的坏文件
        let resources = PHAssetResource.assetResources(for: asset)

        // GAP-R1/R2：**导出全部值得备份的资源**，而不是按 type 挑一个。
        // 旧逻辑挑中渲染后的 JPEG，把 RAW 原图和编辑指令全丢了。
        let classified: [(resource: PHAssetResource, role: String)] = resources
            .compactMap { r in
                guard let role = Self.classifyResource(r) else { return nil }
                return (resource: r, role: role)
            }

        // 主文件选择 + 诊断信息（诊断数组会一路回传 Dart 落进 App 日志）
        let picked = Self.pickPrimaryResource(
            classified, rawResourceCount: resources.count,
            // 同上：编辑过的资产（人像模式 / 实况 / 普通滤镜）都以原图为主文件
            preferOriginal: asset.mediaSubtypes.contains(.photoLive)
                || asset.hasAdjustments
        )
        guard let primary = picked.primary else {
            result(["error": "没有可备份的资源",
                     "resourceDebug": picked.debug])
            return
        }
        // 主文件之外的其他资源（渲染图 / Adjustments.plist / .aae …）
        let extras = classified.filter { $0.resource !== primary }

        // ---- 诊断日志：资源构成 + 主文件选取过程 ----
        // 原生日志与 Dart 写同一个 app.log，所以这段在电脑上也能看到
        for row in picked.debug {
            if let s = row["summary"] {
                AppDelegate.appendLogLine("[info] 导出诊断 $s")
            } else {
                let mark = (row["isPrimary"] as? Bool) == true ? "★主文件" : "        "
                AppDelegate.appendLogLine(
                    "[info] 导出诊断   \(mark) [type(\(row["typeRawValue"] ?? -1))"
                    + "/\(row["typeName"] ?? "?")] role=\(row["role"] ?? "?")"
                    + " uti=\(row["uti"] ?? "?") 文件=\(row["filename"] ?? "?")"
                )
            }
        }
        AppDelegate.appendLogLine(
            "[info] 导出诊断 选中主文件=\(primary.originalFilename)"
            + " uti=\(primary.uniformTypeIdentifier) type(\(primary.type.rawValue))"
            + " 附加资源 \(extras.count) 个"
        )

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = isNetworkAccessAllowed
        let summary = Self.resourceSummary(asset)
        let assetId = asset.localIdentifier

        // 先导主文件，拿到路径后再导出附加资源（附加资源的文件名基于主文件）
        exportResource(primary, to: Self.targetURL(for: targetPath, resource: primary),
                       options: options) { outcome in
            switch outcome {
            case .failure(let error):
                DispatchQueue.main.async {
                    print("PhotoBackup: Failed to write photo: \(error)")
                    AppDelegate.appendLogLine("[error] 导出主文件失败: \(error.localizedDescription)")
                    result(false)
                }
            case .success(let info):
                let mainURL = Self.targetURL(for: targetPath, resource: primary)
                // 导出附加资源：**必须一个一个来**（失败不阻断主文件）
                //
                // 曾经这里用 DispatchGroup 并发导出同一个资产的多个资源，
                // 结果 7 张人像照片里 4 张的 Adjustments.plist 装的是 AAE 的字节
                //（大小、sha256 与 .aae 完全一致，而手机上的真实配方比它大几十字节）。
                // 原因是 PHAssetResourceManager 对**同一资产**并发 requestData 时
                // 会把另一个资源的数据投递过来 —— 回调里拿到的就是错的 resource 数据。
                // 附加资源都是 KB 级，串行导出没有性能代价。
                var extraResults: [[String: Any]] = []
                var failedExtras: [[String: Any]] = []
                var extraIndex = 0

                func exportNextExtra() {
                    if extraIndex >= extras.count {
                        var payload = self.exportResult(
                            path: mainURL.path, sha256: info.sha256,
                            bytes: info.bytes, summary: summary)
                        // 主文件的原始文件名与真实 UTI
                        payload = self.attachPrimaryIdentity(payload, resource: primary)
                        payload["extraResources"] = extraResults
                        payload["failedExtras"] = failedExtras
                        payload["resourceDebug"] = picked.debug
                        DispatchQueue.main.async { result(payload) }
                        return
                    }
                    let item = extras[extraIndex]
                    extraIndex += 1
                    let url = Self.extraResourceURL(
                        mainURL: mainURL, role: item.role, resource: item.resource)
                    // 先整体读进内存，再一次性写盘（见 readResourceIntoMemory 的注释）
                    self.readResourceIntoMemory(item.resource) { r in
                        switch r {
                        case .success(let info2):
                            do {
                                try info2.data.write(to: url)
                            } catch {
                                failedExtras.append([
                                    "role": item.role,
                                    "uti": item.resource.uniformTypeIdentifier,
                                    "filename": item.resource.originalFilename,
                                    "error": "写盘失败: \(error.localizedDescription)",
                                ])
                                exportNextExtra()
                                return
                            }
                            extraResults.append([
                                "role": item.role,
                                "path": url.path,
                                "sha256": info2.sha256,
                                "bytes": info2.data.count,
                                "uti": item.resource.uniformTypeIdentifier,
                                "filename": item.resource.originalFilename,
                                // 诊断用：原槽位信息
                                "typeRawValue": Int(item.resource.type.rawValue),
                                "typeName": Self.resourceTypeName(item.resource.type.rawValue),
                            ])
                        case .failure(let error):
                            // 附加资源导出失败必须留痕 —— 否则清单里凭空少一个文件
                            // 却查不到原因，表现就是「恢复后风格没了」
                            failedExtras.append([
                                "role": item.role,
                                "uti": item.resource.uniformTypeIdentifier,
                                "filename": item.resource.originalFilename,
                                "error": error.localizedDescription,
                            ])
                        }
                        exportNextExtra()
                    }
                }
                exportNextExtra()
            }
        }
    }

    /// 主文件的目标路径：按资源真实 UTI 推导扩展名
    private static func targetURL(for targetPath: String, resource: PHAssetResource) -> URL {
        let ext = preferredExtension(forUTI: resource.uniformTypeIdentifier)
        return URL(fileURLWithPath: targetPath)
            .deletingPathExtension()
            .appendingPathExtension(ext)
    }

    /// 附加资源的文件名：主文件名 + 角色后缀，避免与主文件重名
    private static func extraResourceURL(
        mainURL: URL, role: String, resource: PHAssetResource
    ) -> URL {
        let ext = preferredExtension(forUTI: resource.uniformTypeIdentifier)
        let base = mainURL.deletingPathExtension().lastPathComponent
        return mainURL.deletingLastPathComponent()
            .appendingPathComponent("\(base).\(role).\(ext)")
    }

    // MARK: - 导出视频

    private func exportVideoAsset(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let localIdentifier = args["localIdentifier"] as? String,
              let targetPath = args["targetPath"] as? String else {
            result(false)
            return
        }

        let isNetworkAccessAllowed = args["isNetworkAccessAllowed"] as? Bool ?? true

        let fetchResult = PHAsset.fetchAssets(
            withLocalIdentifiers: [localIdentifier],
            options: nil
        )

        guard let asset = fetchResult.firstObject else {
            result(false)
            return
        }

        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = isNetworkAccessAllowed
        options.deliveryMode = .highQualityFormat
        options.version = .original

        PHImageManager.default().requestExportSession(
            forVideo: asset,
            options: options,
            exportPreset: AVAssetExportPresetPassthrough
        ) { session, info in
            guard let session = session else {
                result(false)
                return
            }

            let targetURL = URL(fileURLWithPath: targetPath)
            let directory = targetURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: nil
            )

            try? FileManager.default.removeItem(at: targetURL)

            session.outputURL = targetURL
            session.outputFileType = .mov

            session.exportAsynchronously {
                switch session.status {
                case .completed:
                    // 系统导出拿不到流式回调，只能导出后读回来算 hash
                    let hash = self.sha256OfFile(at: targetURL.path) ?? ""
                    let attrs = try? FileManager.default
                        .attributesOfItem(atPath: targetURL.path)
                    let bytes = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                    let summary = Self.resourceSummary(asset)
                    // 视频同样要留原名：磁盘名只有「时间 + 资产 ID」
                    let mainResource = PHAssetResource.assetResources(for: asset)
                        .first { $0.type == .video || $0.type == .fullSizeVideo }
                    DispatchQueue.main.async {
                        result(self.attachPrimaryIdentity(
                            self.exportResult(
                                path: targetURL.path,
                                sha256: hash,
                                bytes: bytes,
                                summary: summary),
                            resource: mainResource))
                    }
                case .failed, .cancelled:
                    print("PhotoBackup: Video export failed: \(session.error?.localizedDescription ?? "unknown")")
                    DispatchQueue.main.async { result(false) }
                default:
                    DispatchQueue.main.async { result(false) }
                }
            }
        }
    }

    // MARK: - 导出 Live Photo 配对视频

    private func exportLivePhotoVideo(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let localIdentifier = args["localIdentifier"] as? String,
              let targetPath = args["targetPath"] as? String else {
            result(false)
            return
        }

        let fetchResult = PHAsset.fetchAssets(
            withLocalIdentifiers: [localIdentifier],
            options: nil
        )

        guard let asset = fetchResult.firstObject else {
            result(false)
            return
        }

        let resources = PHAssetResource.assetResources(for: asset)
        // 主图与配对视频必须来自同一次「渲染」，否则 iOS 整条拒收。
        // 主图按 pickPrimaryResource 规则 2 优先取 fullSizePhoto（渲染图），
        // 此时配对视频必须取同批渲染的 fullSizePairedVideo；
        // 原始 pairedVideo 只能配原始 photo（RAW 资产走规则 1，主图是原片）。
        // 之前固定取 pairedVideo，编辑过的实况照片就变成了「渲染图 + 原始视频」，
        // 恢复时表现为写入相册失败，而原生只打印一行 console 日志，界面上看不到。
        let hasRaw = resources.contains { Self.isRawUTI($0.uniformTypeIdentifier) }
        // 实况照片的主图现在取**原始静帧**（见 pickPrimaryResource 的实况分支），
        // 所以配对视频也必须取原始的 pairedVideo —— 两者同源才配得上。
        let mainIsRendered = !hasRaw
            && !asset.mediaSubtypes.contains(.photoLive)
            && resources.contains { $0.type == .fullSizePhoto }
        let videoResource = (mainIsRendered
            ? resources.first(where: { $0.type == .fullSizePairedVideo })
            : nil)
            ?? resources.first(where: { $0.type == .pairedVideo })
            ?? resources.first(where: { $0.type == .fullSizePairedVideo })
        guard let videoResource = videoResource else {
            result(false)
            return
        }

        let targetURL = URL(fileURLWithPath: targetPath)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        // 资源构成只对主照片有意义（配对视频本身就是 asset 的一个资源），
        // 这里仍然附上，好让接收端知道这个文件的来源
        let summary = Self.resourceSummary(asset)

        var responded = false
        exportResource(videoResource, to: targetURL, options: options) { outcome in
            DispatchQueue.main.async {
                guard !responded else { return }
                responded = true
                switch outcome {
                case .success(let info):
                    result(self.attachPrimaryIdentity(
                        self.exportResult(
                            path: targetURL.path,
                            sha256: info.sha256,
                            bytes: info.bytes,
                            summary: summary),
                        resource: videoResource))
                case .failure(let error):
                    print("PhotoBackup: Live Photo video export failed: \(error)")
                    result(false)
                }
            }
        }
    }

    // MARK: - 写入照片到相册

    /// 写入照片。成功时返回「新资产的 localIdentifier」—— 恢复去重要靠它
    /// 追踪「当初导入的那张现在还在不在相册」，失败返回 false。
    private func savePhotoToLibrary(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let filePath = args["filePath"] as? String,
              let creationDateTimeInterval = args["creationDate"] as? Double else {
            result(false)
            return
        }

        let fileURL = URL(fileURLWithPath: filePath)
        guard FileManager.default.fileExists(atPath: filePath) else {
            result(false)
            return
        }

        let creationDate = Date(timeIntervalSince1970: creationDateTimeInterval / 1000.0)
        // 原名回写：不传的话相册里显示的是本地暂存名（20261108_222035_xxx.dng），
        // 恢复出来的照片看起来像外人的文件
        let mainOptions = Self.creationOptions(
            originalFilename: args["mainFilename"] as? String, fileURL: fileURL)
        var newLocalIdentifier: String?

        PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            try? request.addResource(with: .photo, fileURL: fileURL, options: mainOptions)
            request.creationDate = creationDate
            newLocalIdentifier = request.placeholderForCreatedAsset?.localIdentifier
        } completionHandler: { success, error in
            DispatchQueue.main.async {
                if let error = error {
                    print("PhotoBackup: Save photo failed: \(error)")
                }
                if success, let identifier = newLocalIdentifier {
                    result(identifier)
                } else {
                    result(false)
                }
            }
        }
    }

    // MARK: - 写入视频到相册

    private func saveVideoToLibrary(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let filePath = args["filePath"] as? String,
              let creationDateTimeInterval = args["creationDate"] as? Double else {
            result(false)
            return
        }

        let fileURL = URL(fileURLWithPath: filePath)
        guard FileManager.default.fileExists(atPath: filePath) else {
            result(false)
            return
        }

        let creationDate = Date(timeIntervalSince1970: creationDateTimeInterval / 1000.0)
        let mainOptions = Self.creationOptions(
            originalFilename: args["mainFilename"] as? String, fileURL: fileURL)
        var newLocalIdentifier: String?

        PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            try? request.addResource(with: .video, fileURL: fileURL, options: mainOptions)
            request.creationDate = creationDate
            newLocalIdentifier = request.placeholderForCreatedAsset?.localIdentifier
        } completionHandler: { success, error in
            DispatchQueue.main.async {
                if let error = error {
                    print("PhotoBackup: Save video failed: \(error)")
                }
                if success, let identifier = newLocalIdentifier {
                    result(identifier)
                } else {
                    result(false)
                }
            }
        }
    }

    // MARK: - 写入 Live Photo 到相册

    private func saveLivePhotoToLibrary(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let photoPath = args["photoPath"] as? String,
              let videoPath = args["videoPath"] as? String,
              let creationDateTimeInterval = args["creationDate"] as? Double else {
            result(false)
            return
        }

        let photoURL = URL(fileURLWithPath: photoPath)
        let videoURL = URL(fileURLWithPath: videoPath)

        guard FileManager.default.fileExists(atPath: photoPath),
              FileManager.default.fileExists(atPath: videoPath) else {
            result(false)
            return
        }

        let creationDate = Date(timeIntervalSince1970: creationDateTimeInterval / 1000.0)
        // Live Photo 的两个资源各有各的原名（IMG_7677.HEIC / IMG_7677.MOV）
        // fileURL 一起传进去：原名扩展名和真实字节不一致时会被自动纠正
        let photoOptions = Self.creationOptions(
            originalFilename: args["photoFilename"] as? String, fileURL: photoURL)
        let videoOptions = Self.creationOptions(
            originalFilename: args["videoFilename"] as? String, fileURL: videoURL)
        var newLocalIdentifier: String?
        var resourceError: String?

        PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            // 不能用 try?：addResource 抛错时整条请求会变成「没有资源」，
            // performChanges 只回一个含糊的失败，事后完全看不出是哪一步的问题。
            do {
                try request.addResource(with: .photo, fileURL: photoURL, options: photoOptions)
            } catch {
                resourceError = "照片资源被拒收：\(error.localizedDescription)"
            }
            do {
                try request.addResource(with: .pairedVideo, fileURL: videoURL, options: videoOptions)
            } catch {
                resourceError = (resourceError.map { $0 + "；" } ?? "")
                    + "配对视频被拒收：\(error.localizedDescription)"
            }
            request.creationDate = creationDate
            newLocalIdentifier = request.placeholderForCreatedAsset?.localIdentifier
        } completionHandler: { success, error in
            DispatchQueue.main.async {
                let failure = resourceError ?? error?.localizedDescription
                if let failure = failure {
                    print("PhotoBackup: Save Live Photo failed: \(failure)")
                }
                if success, let identifier = newLocalIdentifier, failure == nil {
                    result(["id": identifier])
                } else {
                    result([
                        "id": NSNull(),
                        "error": failure ?? "写入相册失败（系统未返回原因）",
                    ])
                }
            }
        }
    }

    // MARK: - 本地网络权限

    private var bonjourBrowser: NWBrowser?

    /// 主动触发 iOS 的「本地网络」授权询问。
    ///
    /// iOS 14 起访问局域网需要用户授权，但单纯的单播 TCP 连接不足以让系统
    /// 弹出授权窗；未授权时连接会被沙盒直接丢弃，表现为
    /// `No route to host, errno = 65`。发起一次 Bonjour 浏览是明确需要该权限
    /// 的操作，可以稳定把系统询问逼出来。
    private func requestLocalNetworkPermission(result: @escaping FlutterResult) {
        DispatchQueue.main.async {
            if self.bonjourBrowser != nil {
                result(true)
                return
            }

            let browser = NWBrowser(
                for: .bonjour(type: "_http._tcp", domain: nil),
                using: NWParameters()
            )
            self.bonjourBrowser = browser
            browser.stateUpdateHandler = { state in
                print("PhotoBackup: 本地网络权限探测状态: \(state)")
            }
            browser.start(queue: .main)

            // 浏览 1.5 秒足以触发系统询问，之后主动收工
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                browser.cancel()
                self.bonjourBrowser = nil
                result(true)
            }
        }
    }

    // MARK: - 辅助方法

    /// 由资源 UTI 推导文件扩展名（HEIC / JPEG / PNG / RAW / DNG 等）
    private static func preferredExtension(forUTI uti: String) -> String {
        if let type = UTType(uti), let ext = type.preferredFilenameExtension, !ext.isEmpty {
            return ext
        }
        let fallback: [String: String] = [
            "public.heic": "heic",
            "public.heics": "heics",
            "public.heif": "heif",
            "public.jpeg": "jpg",
            "public.png": "png",
            "public.tiff": "tiff",
            "com.compuserve.gif": "gif",
            "public.mpeg-4": "mp4",
            "com.apple.quicktime-movie": "mov",
            "public.raw-image": "raw",
            "public.dng": "dng",
            "com.apple.private.dng-raw-image": "dng",
        ]
        return fallback[uti] ?? "jpg"
    }

    private func isPhotoLibraryAccessGranted(_ status: PHAuthorizationStatus) -> Bool {
        switch status {
        case .authorized:
            return true
        default:
            if #available(iOS 14, *) {
                return status == .limited
            }
            return false
        }
    }

    private func mediaTypeString(_ mediaType: PHAssetMediaType) -> String {
        switch mediaType {
        case .image:
            return "image"
        case .video:
            return "video"
        case .audio:
            return "audio"
        case .unknown:
            return "unknown"
        @unknown default:
            return "unknown"
        }
    }
}

// MARK: - 扫码配置（配对二维码）

/// 全屏扫码界面：相机预览 + 中央取景框，扫到内容立刻回传并关闭。
///
/// ## 为什么解析放在 Dart 侧
/// `pb1|地址|令牌` 这个格式以后还会变（加字段、换版本号），放在原生侧每改一次
/// 都要重新出包测一遍；这里只负责「把扫到的字符串交出去」。
///
/// ## 为什么扫描区域不做裁剪
/// 电脑屏幕上的码经常压在窗口边缘，裁剪 rectOfInterest 会把它们排除在外。
/// 代价是会顺手扫到屏幕上的其他码 —— 但那些码不是 pb1| 开头，Dart 侧会拒绝。
private class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {

    /// 扫描结果，只会被调用一次（取消 / 相机起不来时传 nil）
    var onResult: ((String?) -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    /// 防重复回传：相机可能在同一时刻报多次识别结果
    private var answered = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        title = "扫描配对二维码"

        // 扫码是可选操作，任何时候都必须能退出去
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .cancel,
            target: self,
            action: #selector(cancelTapped)
        )

        let box = UIView(frame: CGRect(x: 0, y: 0, width: 240, height: 240))
        box.center = view.center
        box.layer.borderColor = UIColor.white.cgColor
        box.layer.borderWidth = 2
        box.layer.cornerRadius = 12
        view.addSubview(box)

        let hint = UILabel()
        hint.text = "把电脑屏幕上的二维码放入框内"
        hint.textColor = .white
        hint.font = .systemFont(ofSize: 13)
        hint.textAlignment = .center
        view.addSubview(hint)
        hint.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hint.topAnchor.constraint(equalTo: box.bottomAnchor, constant: 20),
            hint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hint.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
        ])

        if !setupCamera() {
            showError("无法启用相机")
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 预览层要跟着界面尺寸走（横竖屏切换、导航栏显隐）
        previewLayer?.frame = view.layer.bounds
    }

    /// 组装采集链路。返回 false = 相机不可用（模拟器、硬件故障、被占用）
    private func setupCamera() -> Bool {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            return false
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return false }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        // 只认二维码：条码没必要扫，还容易被环境里的其他码干扰
        output.metadataObjectTypes = [.qr]

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.layer.bounds
        view.layer.insertSublayer(preview, at: 0)
        previewLayer = preview
        return true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // startRunning 是同步阻塞调用（可能几百毫秒），放后台起，
        // 否则「取消」按钮的按动画都会卡住。AVCaptureSession 本身线程安全。
        DispatchQueue.global(qos: .userInitiated).async { [session] in
            session.startRunning()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        DispatchQueue.global(qos: .userInitiated).async { [session] in
            session.stopRunning()
        }
    }

    // MARK: - AVCaptureMetadataOutputObjectsDelegate

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !answered else { return }
        // 只认二维码类型；虽然只开了 .qr，仍按类型再确认一次
        //
        // ## 2026-10-21 CI 抓到的编译错误
        //
        // `AVCaptureMetadataMachineReadableCodeObject` 在 iOS 26 SDK 里已经
        // **不存在**（error: cannot find type ... in scope），直接写就编不过。
        // 改走 `AVMetadataMachineReadableCodeObject` —— 它是 iOS 15 起的
        // 新名字，旧名字是同名的 typealias，两个 SDK 上都能编译。
        //
        // 教训与项目里其他 PhotoKit 翻车同源：**类型名不能凭记忆写**，
        // 这类改名 Apple 不公告，只有 CI 能发现。
        for object in metadataObjects {
            guard let code = object as? AVMetadataMachineReadableCodeObject,
                  let text = code.stringValue, !text.isEmpty else {
                continue
            }
            finish(text)
            return
        }
    }

    @objc private func cancelTapped() {
        finish(nil)
    }

    /// 统一出口：回传结果 + 关闭界面，保证只发生一次
    private func finish(_ text: String?) {
        guard !answered else { return }
        answered = true
        let callback = onResult
        onResult = nil
        DispatchQueue.main.async {
            self.dismiss(animated: true) {
                callback?(text)
            }
        }
    }

    private func showError(_ message: String) {
        let label = UILabel()
        label.text = message
        label.textColor = .white
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32),
        ])
        // 相机起不来时用户除了返回没有别的选择，2 秒后自动关掉，
        // 省得对着一个空界面不知道该点哪
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.finish(nil)
        }
    }
}

/// 弹出扫码界面。completion 一定会被调用（nil = 取消 / 失败），不会挂住调用方。
private func presentQRScanner(from root: UIViewController?, completion: @escaping (String?) -> Void) {
    guard let top = topViewController(from: root) else {
        completion(nil)
        return
    }
    let scanner = QRScannerViewController()
    scanner.onResult = completion
    let nav = UINavigationController(rootViewController: scanner)
    nav.modalPresentationStyle = .fullScreen
    top.present(nav, animated: true, completion: nil)
}

/// 顺着 presentedViewController 找到当前最上层的界面。
/// Flutter 引擎的根控制器上可能还压着对话框、其他模态页，直接 present 会冲突。
private func topViewController(from vc: UIViewController?) -> UIViewController? {
    guard var top = vc else { return nil }
    while let presented = top.presentedViewController, !presented.isBeingDismissed {
        top = presented
    }
    return top
}
