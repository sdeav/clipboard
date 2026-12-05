import SwiftUI
import Defaults

struct IgnoreApplicationsSettingsView: View {
  @Default(.ignoredApps) private var ignoredApps

  @State private var isAdding = false
  @State private var fileDialogDirectory = URL(fileURLWithPath: "/Applications", isDirectory: true)
  @State private var runningApplications = [NSRunningApplication]()
  @State private var isEnteringBundleIdentifier = false
  @State private var bundleIdentifierInput = ""
  @State private var selection = ""

  var body: some View {
    VStack(alignment: .leading) {
      List(selection: $selection) {
        ForEach($ignoredApps) { $app in
          if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) {
            Label(
              title: {
                Text(NSWorkspace.shared.applicationName(url: url))
                  .padding(.horizontal, 5)
              },
              icon: {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
              }
            ).frame(height: 32).padding(.horizontal, 5)
          } else {
            Label(
              title: { Text(app).padding(.horizontal, 5) },
              icon: { Image(systemName: "questionmark.circle").imageScale(.large) }
            ).frame(height: 32).padding(.horizontal, 5)
          }
        }
      }.onDeleteCommand {
        remove(selection)
      }

      HStack {
        ControlGroup {
          addApplicationMenu

          Button("", systemImage: "minus") {
            remove(selection)
          }
        }
        .frame(width: 50)
        .fileImporter(
          isPresented: $isAdding,
          allowedContentTypes: [.application]
        ) { result in
          switch result {
          case .success(let appUrl):
            // Sandbox only allows reading apps outside /Applications
            // (e.g. ~/Applications) through the security-scoped URL.
            let isAccessing = appUrl.startAccessingSecurityScopedResource()
            defer {
              if isAccessing {
                appUrl.stopAccessingSecurityScopedResource()
              }
            }

            if let bundle = Bundle(path: appUrl.path),
               let bundleIdentifier = bundle.bundleIdentifier {
              add(bundleIdentifier)
            }
          case .failure(let error):
            print("Failed to select application: \(error)")
          }
        }
        .fileDialogDefaultDirectory(fileDialogDirectory)

        Defaults.Toggle(key: .ignoreAllAppsExceptListed) {
          Text("IgnoredAllAppsExceptListed", tableName: "IgnoreSettings")
        }
      }

      Text("IgnoredAppsDescription", tableName: "IgnoreSettings")
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(.gray)
        .controlSize(.small)
    }
    .padding()
    .onReceive(NSWorkspace.shared.publisher(for: \.runningApplications)) {
      runningApplications = $0
    }
    .sheet(isPresented: $isEnteringBundleIdentifier) {
      bundleIdentifierSheet
    }
  }

  private var addApplicationMenu: some View {
    Menu {
      Button {
        chooseApplication(in: "/Applications")
      } label: {
        Text("ChooseApplication", tableName: "IgnoreSettings")
      }

      Button {
        chooseApplication(in: "/System/Applications")
      } label: {
        Text("ChooseSystemApplication", tableName: "IgnoreSettings")
      }

      Menu {
        ForEach(availableRunningApplications, id: \.bundleIdentifier) { app in
          Button(app.name) { add(app.bundleIdentifier) }
        }
      } label: {
        Text("RunningApplications", tableName: "IgnoreSettings")
      }

      Button {
        bundleIdentifierInput = ""
        isEnteringBundleIdentifier = true
      } label: {
        Text("EnterBundleIdentifier", tableName: "IgnoreSettings")
      }
    } label: {
      Label {
        Text("AddIgnoredApplication", tableName: "IgnoreSettings")
      } icon: {
        Image(systemName: "plus")
      }
      .labelStyle(.iconOnly)
    }
    .menuIndicator(.hidden)
  }

  private var availableRunningApplications: [(bundleIdentifier: String, name: String)] {
    var seen = Set(ignoredApps)
    let applications = runningApplications.compactMap { app -> (bundleIdentifier: String, name: String)? in
      guard app.activationPolicy == .regular,
            let bundleIdentifier = app.bundleIdentifier,
            bundleIdentifier != Bundle.main.bundleIdentifier,
            seen.insert(bundleIdentifier).inserted else {
        return nil
      }

      return (bundleIdentifier, app.localizedName ?? bundleIdentifier)
    }
    return applications.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  private var bundleIdentifierSheet: some View {
    let identifier = IgnoredApplications.normalizedBundleIdentifier(bundleIdentifierInput)

    return VStack(alignment: .leading, spacing: 12) {
      Text("EnterBundleIdentifier", tableName: "IgnoreSettings")
        .font(.headline)

      TextField(text: $bundleIdentifierInput) {
        Text("BundleIdentifier", tableName: "IgnoreSettings")
      }

      HStack {
        Spacer()

        Button(role: .cancel) {
          isEnteringBundleIdentifier = false
        } label: {
          Text("Cancel", tableName: "IgnoreSettings")
        }
        .keyboardShortcut(.cancelAction)

        Button {
          if let identifier {
            add(identifier)
            isEnteringBundleIdentifier = false
          }
        } label: {
          Text("Add", tableName: "IgnoreSettings")
        }
        .keyboardShortcut(.defaultAction)
        .disabled(identifier.map { ignoredApps.contains($0) } ?? true)
      }
    }
    .padding()
    .frame(width: 320)
  }

  private func chooseApplication(in path: String) {
    fileDialogDirectory = URL(fileURLWithPath: path, isDirectory: true)
    isAdding = true
  }

  private func add(_ bundleIdentifier: String) {
    guard !ignoredApps.contains(bundleIdentifier) else { return }

    ignoredApps.append(bundleIdentifier)
  }

  private func remove(_ app: String?) {
    guard let app else { return }

    ignoredApps.removeAll(where: { $0 == app })
  }
}

#Preview {
  IgnoreApplicationsSettingsView()
    .environment(\.locale, .init(identifier: "en"))
}
