import AppKit
import SwiftUI
import WiltedDomain
#if canImport(WiltedProducer)
import WiltedProducer
#endif

extension WiltedMacReportsCard {
    @ViewBuilder var weatherCard: some View {
        WiltedSettingsCard(title: "Weather") {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                if let line = Self.interruptionsOffNote(interruptionsEnabled: settings.interruptionsEnabled) {
                    note(line, id: "wilted-reports-interruptions-off-note")
                }
                Toggle("Weather alerts", isOn: reportsBinding(\.alertsEnabled))
                    .disabled(!settings.interruptionsEnabled)
                    .accessibilityIdentifier("wilted-reports-alerts")
                note("Checks for local National Weather Service alerts using this Mac’s location.",
                     id: "wilted-reports-weather-explanation")
                #if canImport(WiltedProducer)
                roleVoicePicker(
                    title: "Voice",
                    selection: Binding(get: { model.weatherVoiceID }, set: { model.selectWeatherVoice($0) }),
                    identifier: "wilted-reports-weather-voice")
                #endif
                WiltedMacLastWeatherAlertDisclosure(bulletin: model.bulletinHub.lastSpokenWeatherAlert)

                Divider()

                locationSection

                Divider()

                LabeledContent("Weather service contact") {
                    TextField("Weather service contact", text: $contactText, prompt: Text("Email or web address"))
                        .labelsHidden()
                        .frame(maxWidth: 280)
                        .onSubmit(commitContact)
                        .accessibilityIdentifier("wilted-reports-nws-contact")
                }
            }
        }
    }

    // MARK: Location

    @ViewBuilder private var locationSection: some View {
        WiltedSettingsRow(
            "Location", value: Self.statusText(location.status),
            identifier: "wilted-reports-location-status", tone: Self.tone(location.status))
        if location.detail != .usingTyped {
            note(Self.detailText(location.detail), id: "wilted-reports-location-detail")
        }
        locationButton
        LabeledContent("Latitude") {
            TextField("Latitude", text: $latitudeText, prompt: Text("38.90"))
                .labelsHidden()
                .frame(maxWidth: 140)
                .focused($focusedLocationField, equals: .latitude)
                .onSubmit(commitCoordinates)
                .accessibilityIdentifier("wilted-reports-latitude")
        }
        LabeledContent("Longitude") {
            TextField("Longitude", text: $longitudeText, prompt: Text("-77.04"))
                .labelsHidden()
                .frame(maxWidth: 140)
                .focused($focusedLocationField, equals: .longitude)
                .onSubmit(commitCoordinates)
                .accessibilityIdentifier("wilted-reports-longitude")
        }
        note("Used for your local forecast and weather alerts. Leave both blank to use Mac location access.",
             id: "wilted-reports-location-explanation")
        if coordinateProblem {
            Text("Latitude must be from -90 to 90 and longitude from -180 to 180.")
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-reports-coordinate-problem")
        }
    }

    @ViewBuilder private var locationButton: some View {
        switch location.authorization {
        case .notDetermined:
            Button("Allow location access") { location.requestPermission() }
                .accessibilityIdentifier("wilted-reports-location-allow")
        case .denied:
            Button("Open Location settings") { Self.openLocationSettings() }
                .accessibilityIdentifier("wilted-reports-location-open-settings")
        case .authorized:
            Button("Update location") { location.refresh() }
                .accessibilityIdentifier("wilted-reports-location-refresh")
        }
    }

    #if canImport(WiltedProducer)
    func focusLocationFields() {
        Task { @MainActor in
            await Task.yield()
            focusedLocationField = .latitude
        }
    }
    #endif

    private func commitCoordinates() {
        let lat = latitudeText.trimmingCharacters(in: .whitespaces)
        let lon = longitudeText.trimmingCharacters(in: .whitespaces)
        if lat.isEmpty && lon.isEmpty {
            coordinateProblem = false
            setTyped(latitude: nil, longitude: nil)
        } else if let latitude = Double(lat), let longitude = Double(lon),
                  WiltedCoordinates(latitude: latitude, longitude: longitude) != nil {
            coordinateProblem = false
            setTyped(latitude: latitude, longitude: longitude)
        } else {
            coordinateProblem = true
            return
        }
        latitudeText = model.automationSettings.typedLatitude.map(Self.decimal) ?? ""
        longitudeText = model.automationSettings.typedLongitude.map(Self.decimal) ?? ""
    }

    private func setTyped(latitude: Double?, longitude: Double?) {
        model.updateAutomationSettings { current in
            current.updatingReports { $0.typedLatitude = latitude; $0.typedLongitude = longitude }
        }
        location.typedCoordinates = model.automationSettings.typedCoordinates
    }

    private func commitContact() {
        model.updateAutomationSettings { current in current.updatingReports { $0.nwsContact = contactText } }
        contactText = model.automationSettings.nwsContact
    }

    static func statusText(_ status: WiltedLocationStatus) -> String {
        switch status {
        case .none: "Not set up"
        case .denied: "Access off"
        case .noFix: "No fix"
        case .typed: "Typed coordinates"
        case .located: "Located"
        }
    }

    static func tone(_ status: WiltedLocationStatus) -> WiltedStatusTone {
        switch status {
        case .located, .typed: .positive
        case .denied, .noFix: .caution
        case .none: .neutral
        }
    }

    static func detailText(_ detail: WiltedLocationDetail) -> String {
        switch detail {
        case .notRequested:
            "Weather needs a location. Allow access, or type coordinates below."
        case .permissionDenied:
            "Location access is off for Wilted. Allow it in System Settings, or type coordinates below."
        case .wifiOff:
            "Wi-Fi is off. This Mac finds its location from nearby Wi-Fi, so turn Wi-Fi on or type coordinates below."
        case .fixFailed:
            "No location fix yet. Try again, or type coordinates below."
        case .fixDiscardedWifiOff:
            "Wi-Fi turned off while locating, so the result was discarded. Turn Wi-Fi on or type coordinates below."
        case .usingTyped:
            "Using the coordinates you typed."
        case .fixAccepted:
            "Found from nearby Wi-Fi and rounded to about 1 km. Kept in memory only."
        }
    }

    static func decimal(_ value: Double) -> String { String(format: "%g", value) }

    private static func openLocationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
    }
}
