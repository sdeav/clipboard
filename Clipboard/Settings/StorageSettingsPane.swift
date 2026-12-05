import SwiftUI
import Defaults
import Settings

struct StorageSettingsPane: View {
  @Observable
  class ViewModel {
    var saveFiles = false {
      didSet {
        Defaults.withoutPropagation {
          if saveFiles {
            Defaults[.enabledPasteboardTypes].formUnion(StorageType.files.types)
          } else {
            Defaults[.enabledPasteboardTypes].subtract(StorageType.files.types)
          }
        }
      }
    }

    var saveImages = false {
      didSet {
        Defaults.withoutPropagation {
          if saveImages {
            Defaults[.enabledPasteboardTypes].formUnion(StorageType.images.types)
          } else {
            Defaults[.enabledPasteboardTypes].subtract(StorageType.images.types)
          }
        }
      }
    }

    var saveText = false {
      didSet {
        Defaults.withoutPropagation {
          if saveText {
            Defaults[.enabledPasteboardTypes].formUnion(StorageType.text.types)
          } else {
            Defaults[.enabledPasteboardTypes].subtract(StorageType.text.types)
          }
        }
      }
    }

    private var observer: Defaults.Observation?

    init() {
      observer = Defaults.observe(.enabledPasteboardTypes) { change in
        self.saveFiles = change.newValue.isSuperset(of: StorageType.files.types)
        self.saveImages = change.newValue.isSuperset(of: StorageType.images.types)
        self.saveText = change.newValue.isSuperset(of: StorageType.text.types)
      }
    }

    isolated deinit {
      observer?.invalidate()
    }
  }

  enum ClearScope: Identifiable {
    // Removes unpinned items only.
    case unpinned
    // Removes pinned items as well.
    case all

    var id: Self { self }
  }

  enum LimitChoice: Hashable {
    case unlimited
    case preset(Int)
    case custom

    init(_ limit: Int) {
      if limit == HistoryLimit.unlimited {
        self = .unlimited
      } else if HistoryLimit.presets.contains(limit) {
        self = .preset(limit)
      } else {
        self = .custom
      }
    }
  }

  // Retention settings whose change removes existing items, awaiting confirmation.
  struct PendingRetention: Identifiable {
    var limit: Int
    var expiration: HistoryExpiration
    var removedCount: Int

    var id: String { "\(limit)-\(expiration.rawValue)-\(removedCount)" }
  }

  @Default(.historyLimit) private var historyLimit
  @Default(.historyExpiration) private var historyExpiration
  @Default(.binaryPayloadLimit) private var binaryPayloadLimit
  @Default(.sortBy) private var sortBy

  @State private var viewModel = ViewModel()
  @State private var statistics = Storage.Statistics()
  @State private var pendingClear: ClearScope?
  @State private var pendingRetention: PendingRetention?
  @State private var isCustomLimit = false
  @State private var customLimit: Int?

  private let limitFormatter: NumberFormatter = {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.allowsFloats = false
    formatter.minimum = 1
    return formatter
  }()

  private var limitChoice: Binding<LimitChoice> {
    Binding(
      get: { isCustomLimit ? .custom : LimitChoice(historyLimit) },
      set: { choice in
        switch choice {
        case .unlimited:
          isCustomLimit = false
          requestRetention(limit: HistoryLimit.unlimited)
        case .preset(let limit):
          isCustomLimit = false
          requestRetention(limit: limit)
        case .custom:
          isCustomLimit = true
          customLimit = HistoryLimit.effective(historyLimit)
        }
      }
    )
  }

  private var expiration: Binding<HistoryExpiration> {
    Binding(
      get: { historyExpiration },
      set: { requestRetention(expiration: $0) }
    )
  }

  private var statisticsDescription: String {
    String(
      format: NSLocalizedString("StoredItems", tableName: "StorageSettings", comment: ""),
      statistics.itemCount.formatted(),
      statistics.pinnedCount.formatted(),
      statistics.snippetCount.formatted(),
      ByteCountFormatter.string(fromByteCount: statistics.diskUsage, countStyle: .file)
    )
  }

  var body: some View {
    Settings.Container(contentWidth: 450) {
      Settings.Section(
        bottomDivider: true,
        label: { Text("Save", tableName: "StorageSettings") }
      ) {
        Toggle(
          isOn: $viewModel.saveFiles,
          label: { Text("Files", tableName: "StorageSettings") }
        )
        Toggle(
          isOn: $viewModel.saveImages,
          label: { Text("Images", tableName: "StorageSettings") }
        )
        Toggle(
          isOn: $viewModel.saveText,
          label: { Text("Text", tableName: "StorageSettings") }
        )
        Text("SaveDescription", tableName: "StorageSettings")
          .controlSize(.small)
          .foregroundStyle(.gray)
      }

      Settings.Section(label: { Text("PayloadLimit", tableName: "StorageSettings") }) {
        Picker("", selection: $binaryPayloadLimit) {
          ForEach(BinaryPayloadLimit.allCases) { limit in
            Text(limit.description)
          }
        }
        .labelsHidden()
        .frame(width: 160, alignment: .leading)
        .help(Text("PayloadLimitTooltip", tableName: "StorageSettings"))
        .accessibilityLabel(Text("PayloadLimit", tableName: "StorageSettings"))
        Text("PayloadLimitDescription", tableName: "StorageSettings")
          .fixedSize(horizontal: false, vertical: true)
          .controlSize(.small)
          .foregroundStyle(.gray)
      }

      Settings.Section(label: { Text("Size", tableName: "StorageSettings") }) {
        HStack {
          Picker("", selection: limitChoice) {
            Text("SizeUnlimited", tableName: "StorageSettings")
              .tag(LimitChoice.unlimited)
            ForEach(HistoryLimit.presets, id: \.self) { limit in
              Text(limit.formatted())
                .tag(LimitChoice.preset(limit))
            }
            Text("SizeCustom", tableName: "StorageSettings")
              .tag(LimitChoice.custom)
          }
          .labelsHidden()
          .frame(width: 160, alignment: .leading)
          .help(Text("SizeTooltip", tableName: "StorageSettings"))
          .accessibilityLabel(Text("Size", tableName: "StorageSettings"))

          if limitChoice.wrappedValue == .custom {
            TextField("", value: $customLimit, formatter: limitFormatter)
              .frame(width: 90)
              .onSubmit {
                if let limit = customLimit, limit > 0 {
                  requestRetention(limit: limit)
                }
              }
              .help(Text("SizeCustomTooltip", tableName: "StorageSettings"))
              .accessibilityLabel(Text("SizeCustom", tableName: "StorageSettings"))
          }
        }
        Text(statisticsDescription)
          .controlSize(.small)
          .foregroundStyle(.gray)
          .help(Text("CurrentSizeTooltip", tableName: "StorageSettings"))
      }

      Settings.Section(label: { Text("Expiration", tableName: "StorageSettings") }) {
        Picker("", selection: expiration) {
          ForEach(HistoryExpiration.allCases) { expiration in
            Text(expiration.description)
          }
        }
        .labelsHidden()
        .frame(width: 160, alignment: .leading)
        .help(Text("ExpirationTooltip", tableName: "StorageSettings"))
        .accessibilityLabel(Text("Expiration", tableName: "StorageSettings"))
      }

      Settings.Section(label: { Text("SortBy", tableName: "StorageSettings") }) {
        Picker("", selection: $sortBy) {
          ForEach(Sorter.By.allCases) { mode in
            Text(mode.description)
          }
        }
        .labelsHidden()
        .frame(width: 160, alignment: .leading)
        .help(Text("SortByTooltip", tableName: "StorageSettings"))
        .accessibilityLabel(Text("SortBy", tableName: "StorageSettings"))
      }

      Settings.Section(label: { Text("History", tableName: "StorageSettings") }) {
        HStack {
          Button {
            pendingClear = .unpinned
          } label: {
            Text("ClearHistory", tableName: "StorageSettings")
          }
          .help(Text("ClearHistoryTooltip", tableName: "StorageSettings"))
          .accessibilityIdentifier("clear-history")

          Button {
            pendingClear = .all
          } label: {
            Text("ClearAll", tableName: "StorageSettings")
          }
          .help(Text("ClearAllTooltip", tableName: "StorageSettings"))
          .accessibilityIdentifier("clear-all-history")
        }
        // Clearing cannot be undone, so it is always confirmed.
        .confirmationDialog(
          Text("clear_alert_message"),
          isPresented: Binding(
            get: { pendingClear != nil },
            set: { if !$0 { pendingClear = nil } }
          ),
          presenting: pendingClear
        ) { scope in
          Button(role: .destructive) {
            clear(scope)
          } label: {
            Text("clear_alert_confirm")
          }
          .accessibilityIdentifier("confirmation-confirm")
          Button(role: .cancel) {} label: {
            Text("clear_alert_cancel")
          }
        } message: { _ in
          Text("clear_alert_comment")
        }
      }
    }
    .confirmationDialog(
      Text("RetentionAlertTitle", tableName: "StorageSettings"),
      isPresented: Binding(
        get: { pendingRetention != nil },
        set: { if !$0 { pendingRetention = nil } }
      ),
      presenting: pendingRetention
    ) { retention in
      Button(role: .destructive) {
        applyRetention(limit: retention.limit, expiration: retention.expiration)
      } label: {
        Text(String(
          format: NSLocalizedString("RetentionAlertConfirm", tableName: "StorageSettings", comment: ""),
          retention.removedCount.formatted()
        ))
      }
      Button(role: .cancel) {} label: {
        Text("clear_alert_cancel")
      }
    } message: { _ in
      Text("RetentionAlertComment", tableName: "StorageSettings")
    }
    .onAppear {
      isCustomLimit = LimitChoice(historyLimit) == .custom
      customLimit = HistoryLimit.effective(historyLimit)
      statistics = Storage.shared.statistics()
    }
  }

  // Applies retention settings right away unless they remove items, which is confirmed first.
  private func requestRetention(limit: Int? = nil, expiration: HistoryExpiration? = nil) {
    let limit = limit ?? historyLimit
    let expiration = expiration ?? historyExpiration
    let removedCount = (try? Storage.shared.unpinnedItemsExceedingRetention(
      limit: HistoryLimit.effective(limit),
      cutoff: expiration.cutoff(),
      sortBy: sortBy
    ).count) ?? 0

    if removedCount > 0 {
      pendingRetention = PendingRetention(limit: limit, expiration: expiration, removedCount: removedCount)
    } else {
      applyRetention(limit: limit, expiration: expiration)
    }
  }

  private func applyRetention(limit: Int, expiration: HistoryExpiration) {
    pendingRetention = nil
    historyLimit = limit
    historyExpiration = expiration
    isCustomLimit = LimitChoice(limit) == .custom
    History.shared.applyRetention()
    statistics = Storage.shared.statistics()
  }

  private func clear(_ scope: ClearScope) {
    pendingClear = nil
    switch scope {
    case .unpinned:
      History.shared.clear()
    case .all:
      History.shared.clearAll()
    }
    statistics = Storage.shared.statistics()
  }
}

#Preview {
  StorageSettingsPane()
    .environment(\.locale, .init(identifier: "en"))
}
