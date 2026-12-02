import Foundation

actor VMShutdownCoordinator {
    private var activeName: String?
    private var cleanupTask: Task<Void, Never>?
    private var deregister: (@Sendable () async -> Void)?
    private let destroyer: VMDestroyer
    private let logger: Logger

    init(destroyer: VMDestroyer, logger: Logger) {
        self.destroyer = destroyer
        self.logger = logger
    }

    func activate(name: String) {
        activeName = name
        cleanupTask = nil
        deregister = nil
        logger.info("shutdown coordinator activated for VM \(name)")
    }

    func setDeregistration(_ action: @escaping @Sendable () async -> Void) {
        deregister = action
    }

    func cleanup(reason: String? = nil) async {
        let reasonLabel = reason ?? "unspecified"
        if let cleanupTask {
            logger.debug("cleanup already started; waiting for it (reason: \(reasonLabel))")
            await cleanupTask.value
            return
        }
        guard let name = activeName else {
            logger.debug("cleanup skipped: no active VM (reason: \(reasonLabel))")
            return
        }
        logger.info("cleanup start for VM \(name) (reason: \(reasonLabel))")
        let task = Task { [destroyer, deregister] in
            try? await destroyer.destroy(name: name)
            await deregister?()
        }
        cleanupTask = task
        deregister = nil
        await task.value
        logger.info("cleanup complete for VM \(name)")
        activeName = nil
    }
}
