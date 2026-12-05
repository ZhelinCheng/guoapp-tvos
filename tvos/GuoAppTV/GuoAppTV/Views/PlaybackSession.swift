import Foundation
import UIKit

/// 一次看剧的分集逻辑：起播、换集、播完自动下一集、失败换线路、预取下一集、落盘进度、退出时释放会话。
/// 全屏播放页与推荐页的 hero 共用；控件、焦点、弹窗等界面留在各自的视图里。
/// （从 PlayerView 原样搬来，规则判断见 PlaybackRules。）
@MainActor
final class PlaybackSession: ObservableObject {
    let drama: Drama
    let episodes: [Episode]
    @Published private(set) var controller: PlayerController
    @Published private var standby: PlayerController?
    var surfaceControllers: [PlayerController] {
        [controller, standby].compactMap { $0 }
    }
    private let store: Store
    private let preparesNextEpisode: Bool

    @Published private(set) var currentIndex: Int
    @Published private(set) var plan: PlaybackPlan?
    /// 出错时停掉句柄：恢复屏保（避免错误页常亮），重试时照常 load() → play()。
    @Published private(set) var error: String? {
        didSet {
            if error != nil { controller.halt() }
        }
    }

    /// 每次落盘进度前调用（参数为播放位置）；推荐页 hero 换成「真正看满 30 秒」的门槛。
    var saveGate: (Double) -> Bool = { _ in true }
    /// 最后一集播完（或关了自动连播）时调用；全屏播放页传 dismiss。
    var onReachedEnd: (() -> Void)?
    /// 是否允许弹幕（再与设置里的开关相与）；推荐页 hero 的小画面不放弹幕。
    var allowsDanmaku = true

    /// 当前播放位置：已出画面时取播放器的进度，否则是本集的起播位置（转到全屏播放时用）。
    var currentPosition: Double {
        controller.progress.duration > 0 ? controller.progress.position : startPosition
    }

    private var startPosition: Double
    private var loadedIndex: Int?
    private var lastSavedPosition = -1.0
    /// 下一集预取好的播放计划（还剩 60 秒时后台解析好，切集时直接用）。
    /// 当前这集的播放地址是在本机播放服务的第几代时拿到的（见 GatewayGeneration）。
    private var planGeneration = GatewayGeneration()
    private var prefetchedPlan: PlaybackPlan?
    private var prefetchedGeneration = GatewayGeneration()
    /// 预取针对的分集下标（成功或失败都记录，避免失败后反复重试刷接口）。
    private var prefetchedIndex: Int?
    private var prefetchTask: Task<Void, Never>?
    private var prefetchID: UUID?
    private var attemptedStandbyIndex: Int?
    /// 下一集媒体预热（拉播放列表与首个分片，让 CDN 边缘与代理连接先热起来）。
    private var warmTask: Task<Void, Never>?
    /// 当前这次换集 / 重试的加载：新的加载开始或停止时取消旧的，
    /// 只让最后一次加载起播（load() 在解析返回后检查取消）。
    private var loadTask: Task<Void, Never>?

    init(drama: Drama, episodes: [Episode], startIndex: Int, startPosition: Double, store: Store, controller: PlayerController, preparesNextEpisode: Bool = false) {
        self.drama = drama
        self.episodes = episodes
        self.store = store
        self.controller = controller
        self.preparesNextEpisode = preparesNextEpisode
        self.currentIndex = startIndex
        self.startPosition = startPosition
        if preparesNextEpisode { bindActiveEvents(to: controller) }
    }

    // MARK: - 偏好（与设置页的 @AppStorage 同键同默认值，调用时读取）

    private var autoAdvance: Bool { Self.preference("autoAdvance", default: true) }
    private var danmakuEnabled: Bool { allowsDanmaku && Self.preference("danmakuEnabled", default: true) }
    private var preferredQuality: Int { Self.preference("preferredQuality", default: 0) }
    private var playbackSpeed: Double { Self.preference("playbackSpeed", default: 1.0) }
    private var videoEnhancement: Bool { Self.preference("videoEnhancement", default: false) }

    private static func preference<Value>(_ key: String, default fallback: Value) -> Value {
        UserDefaults.standard.object(forKey: key) as? Value ?? fallback
    }

    // MARK: - 起播 / 换集

    func start() {
        startLoad()
    }

    func retry() {
        cancelNextEpisodePreparation()
        startLoad()
    }

    /// 播放中选集：与详情页点分集一致，从头播放。先存好旧集进度并卸下旧集
    /// （保留句柄，切集时复用）；预取若不是为新位置（本集或下一集）准备的，
    /// 释放掉，避免用到过期地址。
    func playEpisode(at index: Int) {
        guard index != currentIndex, episodes.indices.contains(index) else { return }
        saveProgress()
        if promoteStandby(for: index) { return }
        discardStandby()
        loadedIndex = nil
        controller.unload()
        if !PlaybackRules.keepsPrefetch(prefetchedIndex: prefetchedIndex, target: index) {
            cancelNextEpisodePreparation()
        }
        currentIndex = index
        startPosition = 0
        lastSavedPosition = -1
        startLoad()
    }

    /// 离开播放：存好进度、销毁句柄、取消加载与预取，释放核心里的播放会话。
    func stop() {
        saveProgress()
        controller.stop()
        loadedIndex = nil
        cancelNextEpisodePreparation()
        loadTask?.cancel()
        loadTask = nil
        releasePlan(plan)
        plan = nil
    }

    func cancelNextEpisodePreparation() {
        discardStandby()
        attemptedStandbyIndex = nil
        prefetchID = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        warmTask?.cancel()
        warmTask = nil
        releasePlan(prefetchedPlan)
        prefetchedPlan = nil
        prefetchedIndex = nil
    }

    private func releasePlan(_ plan: PlaybackPlan?) {
        guard let plan else { return }
        Task { try? await CoreClient.shared.release(session: plan.session) }
    }

    private func startLoad() {
        loadedIndex = nil
        loadTask?.cancel()
        loadTask = Task { await load() }
    }

    private func load() async {
        guard currentIndex < episodes.count else {
            onReachedEnd?()
            return
        }
        error = nil
        let episode = episodes[currentIndex]
        // 优先用预取好的计划（上一集还剩 60 秒时已后台解析好），
        // 切集时免去再等解析地址，是衔接卡顿的主因之一。
        if prefetchedIndex == currentIndex {
            // 预取还在路上（解析慢于本集剩余时长）：等它回来再用，不要另起一次解析——
            // 核心里新的播放请求会取消进行中的那个（见 CoreRoute），重发等于把等待再算一遍。
            if prefetchedPlan == nil, let inFlight = prefetchTask {
                await inFlight.value
                guard !Task.isCancelled else { return }
            }
            let cached = prefetchedPlan
            prefetchedPlan = nil
            prefetchedIndex = nil
            warmTask?.cancel()
            warmTask = nil
            if let cached {
                let generation = await CoreClient.shared.gatewayGeneration
                if !Task.isCancelled, generation == prefetchedGeneration {
                    play(cached, generation: generation)
                    return
                }
                releasePlan(cached)
                guard !Task.isCancelled else { return }
            }
            // 预取失败过：直接走正常解析（不重试预取）。
        }
        do {
            let resolved = try await CoreClient.shared.resolve(
                drama: drama, episode: episode, quality: preferredQuality
            )
            let generation = await CoreClient.shared.gatewayGeneration
            guard !Task.isCancelled else {
                releasePlan(resolved)
                return
            }
            play(resolved, generation: generation)
        } catch {
            guard !Task.isCancelled else { return }
            DiagnosticLog.record("resolve failed: \(error.localizedDescription)")
            self.error = error.localizedDescription
        }
    }

    private func play(_ next: PlaybackPlan, generation: GatewayGeneration) {
        let previous = plan
        plan = next
        planGeneration = generation
        loadedIndex = currentIndex
        controller.play(plan: next, start: startPosition, danmakuEnabled: danmakuEnabled, speed: playbackSpeed, enhancement: videoEnhancement)
        if previous?.session != next.session { releasePlan(previous) }
    }

    // MARK: - 全屏备用播放器

    private func bindActiveEvents(to player: PlayerController) {
        player.onEnded = { [weak self, weak player] in
            guard let self, player === controller, loadedIndex == currentIndex else { return }
            handleEnded()
        }
        player.onFailed = { [weak self, weak player] in
            Task { @MainActor [weak self, weak player] in
                guard let self, player === controller, loadedIndex == currentIndex else { return }
                await handleFailed()
            }
        }
    }

    private func prepareStandbyIfNeeded(position: Double, duration: Double) {
        let index = currentIndex + 1
        guard preparesNextEpisode, autoAdvance, standby == nil, attemptedStandbyIndex != index,
              prefetchedIndex == index, let prefetchedPlan, prefetchedGeneration == planGeneration,
              !controller.isPaused, UIApplication.shared.applicationState == .active,
              PlaybackRules.shouldPrepareStandby(position: position, duration: duration, speed: playbackSpeed)
        else { return }

        attemptedStandbyIndex = index
        warmTask?.cancel()
        warmTask = nil
        let player = PlayerController()
        player.onFailed = { [weak self, weak player] in
            // Leave the resolved plan available for the ordinary single-player path.
            Task { @MainActor [weak self, weak player] in
                guard let self, let player, player === standby else { return }
                discardStandby()
            }
        }
        player.onEnded = player.onFailed
        standby = player
        player.prepareStandby(plan: prefetchedPlan, speed: playbackSpeed, enhancement: videoEnhancement)
    }

    private func discardStandby() {
        standby?.stop()
        standby = nil
    }

    private func promoteStandby(for index: Int) -> Bool {
        guard index == prefetchedIndex, let next = prefetchedPlan, let standby, standby.isStandbyReady,
              prefetchedGeneration == planGeneration, UIApplication.shared.applicationState == .active
        else { return false }

        let previous = controller
        let previousPlan = plan
        previous.retire()
        loadTask?.cancel()
        loadTask = nil
        prefetchedPlan = nil
        prefetchedIndex = nil
        attemptedStandbyIndex = nil
        plan = next
        currentIndex = index
        loadedIndex = index
        startPosition = 0
        lastSavedPosition = -1
        error = nil
        bindActiveEvents(to: standby)
        controller = standby
        self.standby = nil
        standby.activateStandby(speed: playbackSpeed, danmakuEnabled: danmakuEnabled)
        DiagnosticLog.record("episode \(episodes[index].number) switched using the prepared player")
        Task {
            // Stop the old instance after enabling the new one; Vulkan teardown can block.
            previous.stop()
            if previousPlan?.session != next.session { releasePlan(previousPlan) }
        }
        return true
    }

    /// 播放器报失败时记下原因：mpv 的错误、本机播放服务还在不在、它对这个地址回了什么
    /// （连不上 = 服务没了；502 之类 = 服务在、取不到片源）。
    private func recordFailure(of plan: PlaybackPlan) {
        let playerError = controller.lastError
        let address = plan.url
        Task.detached(priority: .utility) {
            var detail = "direct address"
            if let endpoint = GatewayEndpoint(planURL: address) {
                let path = URLComponents(string: address)?.percentEncodedPath ?? "/"
                detail = "gateway \(endpoint.host):\(endpoint.port) -> \(endpoint.statusLine(path: path))"
            }
            DiagnosticLog.record("playback failed: mpv \"\(playerError)\"; \(detail)")
        }
    }

    // MARK: - 播放器事件

    func handleEnded() {
        if loadedIndex == currentIndex, controller.progress.duration > 0 {
            saveProgress(position: controller.progress.duration, duration: controller.progress.duration)
        }
        if autoAdvance, currentIndex + 1 < episodes.count {
            if promoteStandby(for: currentIndex + 1) { return }
            discardStandby()
            currentIndex += 1
            startPosition = 0
            lastSavedPosition = -1
            startLoad()
        } else {
            onReachedEnd?()
        }
    }

    func handleFailed() async {
        guard let plan else { return }
        let failedIndex = currentIndex
        let failedController = controller
        cancelNextEpisodePreparation()
        recordFailure(of: plan)
        // App 挂起期间系统回收了核心的本机播放服务（见 GatewayGeneration）：这个地址是在那之前拿到的，
        // 连不上不是片源的问题。让核心恢复服务，从刚才的位置重新起播，不显示「播放失败」。
        await CoreClient.shared.reviveGateway()
        let generation = await CoreClient.shared.gatewayGeneration
        guard currentIndex == failedIndex, loadedIndex == failedIndex, controller === failedController,
              self.plan?.session == plan.session else { return }
        if generation != planGeneration {
            DiagnosticLog.record("playback restarted: the gateway was lost since this episode started")
            let position = controller.progress.position
            if position > 0 { startPosition = position }
            startLoad()
            return
        }
        if plan.hasAlternative {
            do {
                let next = try await CoreClient.shared.fallback(plan: plan)
                guard currentIndex == failedIndex, loadedIndex == failedIndex, controller === failedController,
                      self.plan?.session == plan.session else {
                    if next.session != plan.session { releasePlan(next) }
                    return
                }
                startPosition = 0
                play(next, generation: generation)
            } catch {
                guard currentIndex == failedIndex, loadedIndex == failedIndex, controller === failedController,
                      self.plan?.session == plan.session else { return }
                self.error = error.localizedDescription
            }
        } else {
            let detail = controller.lastError.isEmpty ? controller.debugInfo : controller.lastError
            self.error = detail.isEmpty ? "播放失败，请返回重试" : "播放失败，请返回重试（\(detail)）"
        }
    }

    func handleProgress(position: Double, duration: Double) {
        guard loadedIndex == currentIndex, position > 0, duration > 0 else { return }
        if preparesNextEpisode, UIApplication.shared.applicationState != .active { return }
        maybePrefetchNext(position: position, duration: duration)
        prepareStandbyIfNeeded(position: position, duration: duration)
        // 与 Dart 侧一致：约每 5 秒落一次进度，避免频繁写盘。
        guard PlaybackRules.shouldSaveProgress(position: position, lastSaved: lastSavedPosition) else { return }
        lastSavedPosition = position
        saveProgress(position: position, duration: duration)
    }

    /// 当前集还剩 60 秒时，后台解析下一集播放地址。支持备用播放器时由它负责媒体加载，
    /// 其余场景继续用 URLSession 预热媒体通道。
    private func maybePrefetchNext(position: Double, duration: Double) {
        guard let nextIndex = PlaybackRules.prefetchIndex(
            position: position,
            duration: duration,
            currentIndex: currentIndex,
            episodeCount: episodes.count,
            prefetchedIndex: prefetchedIndex,
            prefetchInFlight: prefetchTask != nil
        ) else { return }
        prefetchedIndex = nextIndex
        let episode = episodes[nextIndex]
        let id = UUID()
        prefetchID = id
        prefetchTask = Task {
            defer {
                if prefetchID == id {
                    prefetchID = nil
                    prefetchTask = nil
                }
            }
            guard let plan = try? await CoreClient.shared.resolve(
                drama: drama, episode: episode, quality: preferredQuality
            ) else { return }
            let generation = await CoreClient.shared.gatewayGeneration
            // 解析完成时若用户已不在触发那集（已切走/已退出），
            // 预取的计划用不上，释放其会话避免泄漏；
            // 若已经自动切到这一集（load() 在等这份计划），同样算命中。
            guard !Task.isCancelled, prefetchID == id, prefetchedIndex == nextIndex,
                  currentIndex + 1 == nextIndex || currentIndex == nextIndex else {
                releasePlan(plan)
                return
            }
            prefetchedGeneration = generation
            prefetchedPlan = plan
            prepareStandbyIfNeeded(position: controller.progress.position, duration: controller.progress.duration)
            if (!preparesNextEpisode || !autoAdvance), currentIndex != nextIndex {
                warmUpNextMedia(plan: plan)
            }
        }
    }

    func saveProgress(position: Double? = nil, duration: Double? = nil) {
        guard loadedIndex == currentIndex, currentIndex < episodes.count else { return }
        let position = position ?? controller.progress.position
        let duration = duration ?? controller.progress.duration
        guard position > 0, duration > 0, saveGate(position) else { return }
        let episode = episodes[currentIndex]
        store.saveProgress(WatchProgress(
            drama: drama,
            episode: episode.number,
            episodeTitle: episode.title,
            position: position,
            duration: duration,
            updatedAt: Date()
        ))
    }

    // MARK: - 下一集媒体预热

    /// 预取解析成功后，把下一集的媒体通道先热起来：HLS 拉一遍播放列表并取首个分片的
    /// 前 128KB，直链文件取最前面 2 字节。目的不是替播放器下载数据（播放器打开文件
    /// 仍走自己的连接），而是让 DNS、CDN 边缘缓存（首分片回源）与本地代理的上游连接
    /// 提前就绪，削掉切集打开文件时最冷的那一段。全程尽力而为，失败静默放弃。
    private func warmUpNextMedia(plan: PlaybackPlan) {
        warmTask?.cancel()
        let urlString = plan.url
        let headers = plan.local ? [:] : plan.headers
        warmTask = Task.detached {
            await Self.warmMedia(urlString: urlString, headers: headers)
        }
    }

    nonisolated private static func warmMedia(urlString: String, headers: [String: String]) async {
        guard let url = URL(string: urlString) else { return }
        func request(_ target: URL, range: String?) -> URLRequest {
            var req = URLRequest(url: target, timeoutInterval: 15)
            for (key, value) in headers { req.setValue(value, forHTTPHeaderField: key) }
            if let range { req.setValue(range, forHTTPHeaderField: "Range") }
            return req
        }
        do {
            if urlString.contains(".m3u8") {
                var playlistURL = url
                // 主列表 → 变体列表 → 媒体列表，最多跟两层。
                for _ in 0..<2 {
                    let (data, _) = try await URLSession.shared.data(for: request(playlistURL, range: nil))
                    guard let text = String(data: data, encoding: .utf8) else { return }
                    let firstURI = text.split(separator: "\n")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .first { !$0.isEmpty && !$0.hasPrefix("#") }
                    guard let firstURI, let next = URL(string: firstURI, relativeTo: playlistURL)?.absoluteURL else { return }
                    if text.contains("#EXT-X-STREAM-INF") {
                        playlistURL = next
                        continue
                    }
                    _ = try? await URLSession.shared.data(for: request(next, range: "bytes=0-131071"))
                    return
                }
            } else {
                _ = try? await URLSession.shared.data(for: request(url, range: "bytes=0-1"))
            }
        } catch {
            // 预热失败不影响播放，静默放弃。
        }
    }
}
