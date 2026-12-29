import Foundation
import Combine

// MARK: - Search debouncer

@MainActor
class SearchDebouncer: ObservableObject {
    @Published var searchText: String = ""
    @Published var debouncedText: String = ""

    private var pipelineCancellable: AnyCancellable?
    private var debounceTask: Task<Void, Never>?
    private let debounceDelay: TimeInterval

    init(delay: TimeInterval = 0.3) {
        self.debounceDelay = max(0, delay)
        setupPipeline()
    }

    private func setupPipeline() {
        pipelineCancellable = $searchText
            .removeDuplicates()
            .sink { [weak self] value in
                guard let self else { return }
                self.debounceTask?.cancel()
                self.debounceTask = nil

                // Flush empty string immediately so clearing search never lags by 300ms.
                if value.isEmpty {
                    if self.debouncedText != "" {
                        self.debouncedText = ""
                    }
                    return
                }

                let delayNanos = UInt64(self.debounceDelay * 1_000_000_000)
                self.debounceTask = Task { @MainActor [weak self] in
                    if delayNanos > 0 {
                        try? await Task.sleep(nanoseconds: delayNanos)
                    }
                    guard !Task.isCancelled, let self else { return }
                    if self.debouncedText != value {
                        self.debouncedText = value
                    }
                }
            }
    }

    /// Cancels any pending debounced update while keeping the debouncer restartable for future input.
    func cancel() {
        debounceTask?.cancel()
        debounceTask = nil
    }

    func reset() {
        cancel()
        searchText = ""
        debouncedText = ""
    }
}

