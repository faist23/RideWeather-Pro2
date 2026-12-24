//
//  WeatherViewModel.swift
//  RideWeather Pro
//
//  Created by Craig Faist on 8/16/25.
//

import SwiftUI
import Combine
import CoreLocation
import MapKit

@MainActor
class WeatherViewModel: ObservableObject {
    // MARK: - Published Properties
    @Published var displayWeather: DisplayWeatherModel?
    @Published var hourlyForecast: [HourlyForecast] = []
    @Published var allHourlyData: [HourlyForecast] = []
    @Published var dailyForecast: [DailyForecast] = []
    @Published var rideDate: Date = Date()
    @Published var enhancedInsights: EnhancedWeatherInsights?
    @Published var optimalStartTimes: [OptimalStartTime] = []
    
    @Published var settings: AppSettings {
        didSet {
            let unitsChanged = oldValue.units != settings.units
            if unitsChanged {
                // Convert before saving so the converted speed is persisted
                // (assigning here does not re-run this observer).
                let currentSpeed = Double(averageSpeedInput) ?? settings.averageSpeed
                if oldValue.units == .metric && settings.units == .imperial {
                    let newSpeed = currentSpeed * 0.621371
                    averageSpeedInput = String(format: "%.1f", newSpeed)
                    settings.averageSpeed = newSpeed
                } else if oldValue.units == .imperial && settings.units == .metric {
                    let newSpeed = currentSpeed * 1.60934
                    averageSpeedInput = String(format: "%.1f", newSpeed)
                    settings.averageSpeed = newSpeed
                }
            }

            // WeatherRepository and the watch sync read units/provider back from
            // storage, so those changes must land before any fetch. Everything
            // else (slider drags, steppers) is debounced.
            let providerChanged = oldValue.weatherProvider != settings.weatherProvider
            scheduleSettingsSave(immediately: unitsChanged || providerChanged)

            if unitsChanged {
                Task { await fetchAllWeather() }
            }
        }
    }

    /// Pending debounced settings write, if any.
    private var pendingSettingsSave: Task<Void, Never>?
    /// Quiet period before a debounced settings write.
    private static let settingsSaveDelay: Duration = .milliseconds(500)

    /// Persists `settings`, either now or after `settingsSaveDelay` of no
    /// further changes (each call replaces any pending write).
    private func scheduleSettingsSave(immediately: Bool) {
        pendingSettingsSave?.cancel()
        pendingSettingsSave = nil

        guard !immediately else {
            persistSettings()
            return
        }
        pendingSettingsSave = Task { [weak self] in
            try? await Task.sleep(for: Self.settingsSaveDelay)
            guard !Task.isCancelled, let self else { return }
            self.pendingSettingsSave = nil
            self.persistSettings()
        }
    }

    private func persistSettings() {
        UserDefaultsManager.shared.saveSettings(settings)
        FTPHistory.shared.recordCurrent(watts: settings.functionalThresholdPower)
    }

    /// Writes any debounced settings change now. Call when the app leaves the
    /// foreground so a change made just before suspension isn't lost.
    func flushPendingSettingsSave() {
        guard pendingSettingsSave != nil else { return }
        scheduleSettingsSave(immediately: true)
    }
    @Published var routePoints: [CLLocationCoordinate2D] = []
    @Published var authoritativeRouteDistanceMeters: Double? = nil
    @Published var weatherDataForRoute: [RouteWeatherPoint] = []
    @Published var routeAirQuality: RouteAirQualitySummary? = nil
    @Published var currentAirQuality: CurrentAirQuality? = nil
    /// Official AQI per displayed forecast hour (keys are `HourlyForecast.date`
    /// values); hourly cards show a warning chip when a value crosses the floor.
    @Published var hourlyAirQuality: [Date: CurrentAirQuality] = [:]
    @Published var averageSpeedInput: String = "16.5"
    @Published var locationName: String = "Loading location..."
    @Published var uiState: UIState = .loading
    @Published var currentLocation: CLLocation?
    
    // Multiple weather alerts support
    @Published var weatherAlerts: [WeatherAlert] = []
    
    @Published var processingStatus: String = ""
    @Published var pacingGenerationStatus: String = ""
    
    // Filename tracking properties
    @Published var lastImportedFileName: String? = nil
    @Published var importedRouteDisplayName: String = ""
    @Published var importSource: String? = nil
    
    // Advanced pacing properties
    @Published var advancedController: AdvancedCyclingController?
    @Published var isGeneratingAdvancedPlan = false
    @Published var intensityAdjustment: Double = 0.0
    @Published var advancedPlanError: String?
    @Published var selectedPacingStrategy: PacingStrategy = .balanced
    
    // MARK: - Analytics Properties
    @Published var showingAnalytics = false
    
    @Published var elevationAnalysis: ElevationAnalysis?
    @Published var powerAnalysisResult: PowerRouteAnalysisResult?
    
    @Published var enhancedRoutePoints: [EnhancedRoutePoint] = []
    @Published var routeIntelligenceResult: RouteSummaryResult?
    
    @Published var currentRideAnalyzer: RideFileAnalyzer?
    @Published var lastPowerAnalysis: PowerRouteAnalysisResult?
    
    // MARK: - Dependencies
    let initialDataLoaded = PassthroughSubject<Void, Never>()
    private var hasLoadedInitialData = false
    @Published private(set) var isConnected = true
    private let networkMonitor = NetworkMonitor.shared
    private let weatherRepo = WeatherRepository()
    private let locationManager = LocationManager()
    private let hapticsManager = HapticsManager.shared
    private let cityNameResolver = CityNameResolver()
    private var cancellables = Set<AnyCancellable>()

    // MARK: Live-weather fetch coordination
    /// Distance a new GPS fix must be from the last-fetched location before
    /// live weather is re-fetched automatically (and the radius within which
    /// concurrent fetch requests are coalesced).
    private static let refetchDistanceMeters: CLLocationDistance = 1_000
    /// Location the most recent live-weather fetch was started for.
    private var lastFetchedLocation: CLLocation?
    /// The live-weather fetch currently running, if any.
    private var weatherFetchTask: Task<Void, Never>?
    /// Units/provider the in-flight fetch was started with; a fetch with
    /// different settings is never coalesced into it.
    private var weatherFetchSettingsKey: String?
    /// Incremented per fetch; a fetch only applies results while it is the newest.
    private var weatherFetchGeneration = 0
    
    // MARK: - Computed Properties
    var locationDisplayName: String { locationName.isEmpty ? "Current Location" : locationName }
    var formattedRideDate: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: rideDate)
    }
    var isLoading: Bool {
        if case .loading = uiState { return true }
        if case .parsing = uiState { return true }
        return false
    }
    var errorMessage: String? {
        if case .error(let msg) = uiState { return msg }
        return nil
    }
    
    var averageSpeedMetersPerSecond: Double {
        guard let speed = Double(averageSpeedInput) else { return 7.15 }
        let baseSpeed = settings.units == .metric ? speed * 1000 / 3600 : speed * 0.44704
        
        print("Base speed calculation: \(speed) \(settings.units.speedUnitAbbreviation) = \(baseSpeed) m/s")
        
        return baseSpeed
    }
    
    // Computed property for route display name
    var routeDisplayName: String {
        get {
            if !importedRouteDisplayName.isEmpty {
                return importedRouteDisplayName
            }
            if let fileName = lastImportedFileName, !fileName.isEmpty {
                return cleanFileName(fileName)
            }
            return "Imported Route"
        }
        set {
            importedRouteDisplayName = newValue
        }
    }
    
    // MARK: - Analytics Computed Properties
    var hourlyForecasts: [HourlyForecast] {
        return allHourlyData.isEmpty ? hourlyForecast : allHourlyData
    }
    
    var finalPacingPlan: PacingPlan? {
        // This will return the original plan if adjustment is 0, or the tweaked plan otherwise.
        return advancedController?.pacingPlan?.applying(intensityAdjustment: intensityAdjustment)
    }
    
    // MARK: - Init
    init() {
        self.settings = UserDefaultsManager.shared.loadSettings()
        self.averageSpeedInput = String(settings.averageSpeed)

        // Rides already synced were scored with this FTP, so keep it before it can change.
        if UserDefaults.standard.object(forKey: "lastTrainingLoadSync") != nil {
            FTPHistory.shared.seedIfEmpty(watts: settings.functionalThresholdPower)
        }

        networkMonitor.$isConnected
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                guard let self = self else { return }
                self.isConnected = connected
                if !connected {
                    // Went offline — surface an error immediately so the launch screen
                    // can dismiss instead of spinning forever.
                    self.uiState = .error("No internet connection. Check your network and try again.")
                    if !self.hasLoadedInitialData {
                        self.hasLoadedInitialData = true
                        self.initialDataLoaded.send()
                    }
                } else if connected && self.displayWeather == nil {
                    // Came back online with no data yet — retry automatically.
                    if let location = self.currentLocation ?? self.locationManager.location {
                        Task { @MainActor in await self.fetchAllWeather(for: location) }
                    }
                }
            }
            .store(in: &cancellables)

        // Track every fix (not just the first) so refreshes use where the
        // rider is now. Re-fetch automatically on the first fix, or once the
        // rider has moved far enough that the forecast is for another place.
        locationManager.$location
            .compactMap { $0 }
            .sink { [weak self] location in
                guard let self = self else { return }
                self.currentLocation = location
                if let last = self.lastFetchedLocation,
                   location.distance(from: last) < Self.refetchDistanceMeters {
                    return
                }
                Task { @MainActor in await self.fetchAllWeather(for: location) }
            }
            .store(in: &cancellables)

        locationManager.$authorizationStatus
            .sink { [weak self] status in
                guard let self = self else { return }
                if status == .denied {
                    self.uiState = .error("Location access denied. Enable it in Settings.")
                    if !self.hasLoadedInitialData {
                        self.hasLoadedInitialData = true
                        self.initialDataLoaded.send()
                    }
                }
            }
            .store(in: &cancellables)

        locationManager.requestLocationAccess()
    }
    
    // MARK: - Filename Helper Methods
    
    /// Cleans up filename for display by removing extension and path components
    private func cleanFileName(_ fileName: String) -> String {
        let url = URL(fileURLWithPath: fileName)
        let nameWithoutExtension = url.deletingPathExtension().lastPathComponent
        
        // Replace underscores and hyphens with spaces for better readability
        return nameWithoutExtension
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "\n", with: " ") 
    }
    
    /// Generates export filename with custom suffix
    func generateExportFilename(
        baseName: String? = nil,
        suffix: String,
        extension fileExtension: String
    ) -> String {
        let routeName: String
        
        // PRIORITY: baseName > importedRouteDisplayName > lastImportedFileName > default
        if let baseName = baseName, !baseName.isEmpty {
            routeName = baseName
        } else if !importedRouteDisplayName.isEmpty {
            // Check stored display name FIRST
            routeName = importedRouteDisplayName
        } else if let fileName = lastImportedFileName, !fileName.isEmpty {
            routeName = cleanFileName(fileName)
        } else {
            routeName = "route"
        }
        
        // Clean the route name for filename use
        let cleanName = routeName
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
        
        return "\(cleanName)-\(suffix).\(fileExtension)"
    }
    
    // MARK: - Route Import Methods (Updated)
    
    func importRoute(from url: URL) {
        Task {
            // Use .loading immediately (Indeterminate Spinner)
            // This ensures we see "Working" the whole time, not a progress bar.
            uiState = .loading
            processingStatus = "Reading file..."

            weatherDataForRoute = []
            routeAirQuality = nil
            routePoints = []
            elevationAnalysis = nil
            authoritativeRouteDistanceMeters = nil
            
            clearAdvancedPlan()
            
            let fileName = url.lastPathComponent
            self.lastImportedFileName = fileName
            self.importedRouteDisplayName = cleanFileName(fileName)
            
            self.importSource = nil
            
            let parser = RouteParser()
            let isAccessing = url.startAccessingSecurityScopedResource()
            defer { if isAccessing { url.stopAccessingSecurityScopedResource() } }
            
            do {
                let fileData = try Data(contentsOf: url)
                let fileExtension = url.pathExtension.lowercased()
                
                // Stage 1: Parsing
                processingStatus = "Parsing \(fileExtension.uppercased()) data..."
                await Task.yield() // Let UI update
                
                let result: (coordinates: [CLLocationCoordinate2D], elevationAnalysis: ElevationAnalysis?)
                
                if fileExtension == "gpx" {
                    result = try parser.parseWithElevation(gpxData: fileData)
                } else if fileExtension == "fit" {
                    result = try parser.parseWithElevation(fitData: fileData)
                } else {
                    throw RouteParseError.unknownFileType
                }
                
                // Stage 2: Processing coordinates
                processingStatus = "Processing \(result.coordinates.count) GPS points..."
                await Task.yield()
                
                self.routePoints = result.coordinates
                self.elevationAnalysis = result.elevationAnalysis
                self.authoritativeRouteDistanceMeters = self.calculateTotalDistance(result.coordinates)
                self.powerAnalysisResult = nil
                
                // Stage 3: Analyzing elevation
                if let analysis = result.elevationAnalysis, analysis.hasActualData {
                    processingStatus = "Analyzing elevation profile..."
                    await Task.yield()
                }
                
                // Stage 4: Building route structure
                processingStatus = "Building route structure..."
                await self.finalizeRouteImport()
                
                // Stage 5: Fetching weather
                processingStatus = "Fetching extended weather data..."
                try await self.fetchExtendedHourlyData()
                
                processingStatus = ""
                uiState = .loaded
                hapticsManager.triggerSuccess()
            } catch {
                self.lastImportedFileName = nil
                self.importedRouteDisplayName = ""
                processingStatus = ""
                uiState = .error("Failed to parse route file: \(error.localizedDescription)")
                hapticsManager.triggerError()
            }
        }
    }
    
    // MARK: - Existing Methods (unchanged)
    
    /// User-initiated refresh (pull-to-refresh, tab re-selection, retry).
    ///
    /// Uses the rider's latest known position — not the launch location — and
    /// asks for a fresh GPS fix; if that fix lands far from where we fetched,
    /// the location subscription re-fetches for it.
    func refreshWeather() async {
        rideDate = Date()
        locationManager.requestLocationAccess()
        guard let location = locationManager.location ?? currentLocation else { return }
        await fetchAllWeather(for: location, successHaptic: false)
    }

    /// Fetches all live weather (current, hourly, extended hourly + AQI,
    /// daily) for a location. Concurrent requests for roughly the same place
    /// and settings share one in-flight fetch; a superseded fetch never
    /// overwrites newer results.
    func fetchAllWeather(for initialLocation: CLLocation? = nil, successHaptic: Bool = true) async {
        guard locationManager.authorizationStatus != .denied else { return }
        guard let location = initialLocation ?? locationManager.location else {
            uiState = .loading
            return
        }

        let settingsKey = "\(settings.units.rawValue)|\(settings.weatherProvider.syncToken)"
        if let inFlight = weatherFetchTask,
           weatherFetchSettingsKey == settingsKey,
           let last = lastFetchedLocation,
           location.distance(from: last) < Self.refetchDistanceMeters {
            await inFlight.value
            return
        }

        weatherFetchGeneration += 1
        let generation = weatherFetchGeneration
        lastFetchedLocation = location
        weatherFetchSettingsKey = settingsKey

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performWeatherFetch(for: location, generation: generation, successHaptic: successHaptic)
        }
        weatherFetchTask = task
        await task.value
        if weatherFetchGeneration == generation {
            weatherFetchTask = nil
            weatherFetchSettingsKey = nil
        }
    }

    private func performWeatherFetch(for location: CLLocation, generation: Int, successHaptic: Bool) async {
        /// True while this fetch is still the newest; stale results are dropped.
        func isCurrent() -> Bool { generation == weatherFetchGeneration }

        // ✅ SAVE LOCATION FOR WIDGET
        saveLocationForWidget(location)

        uiState = .loading
        Task { await cityNameResolver.getCityName(for: location, into: self) }

        do {
            let completeData = try await weatherRepo.fetchCompleteWeatherData(
                for: location,
                units: settings.units.rawValue
            )
            guard isCurrent() else { return }
            await processWeatherData(current: completeData.current, forecast: completeData.forecast)
            self.enhancedInsights = completeData.enhancedInsights
            scheduleCurrentAirQualityUpdate(location: location, fallbackComponents: completeData.airPollution.list.first?.components)
            try await fetchExtendedHourlyData()
            guard isCurrent() else { return }

            // Fetch daily separately
            do {
                let dailyItems = try await weatherRepo.fetchDailyForecast(for: location, units: settings.units.rawValue)
                guard isCurrent() else { return }
                let limit = settings.weatherProvider == .apple ? 10 : 8
                self.dailyForecast = dailyItems.prefix(limit).map { WeatherMapper.mapDailyItem($0) }
            } catch {
                guard isCurrent() else { return }
                print("⚠️ Failed loading daily forecast: \(error.localizedDescription)")
                self.dailyForecast = []
            }

            uiState = .loaded
            if successHaptic { hapticsManager.triggerSuccess() }

            if !hasLoadedInitialData {
                hasLoadedInitialData = true
                initialDataLoaded.send()
            }
        } catch {
            guard isCurrent() else { return }
            if !isConnected {
                uiState = .error("No internet connection. Check your network and try again.")
            } else {
                uiState = .error("Failed to fetch weather: \(error.localizedDescription)")
            }
            hapticsManager.triggerError()
            if !hasLoadedInitialData {
                hasLoadedInitialData = true
                initialDataLoaded.send()
            }
        }
    }
    
    private func saveLocationForWidget(_ location: CLLocation) {
        // Try BOTH standard and shared
        let sharedDefaults = UserDefaults(suiteName: "group.com.ridepro.rideweather")
        let standardDefaults = UserDefaults.standard
        
        // Save to shared
        sharedDefaults?.set(location.coordinate.latitude, forKey: "user_latitude")
        sharedDefaults?.set(location.coordinate.longitude, forKey: "user_longitude")
        sharedDefaults?.synchronize()
        
        // Also save to standard (for debugging)
        standardDefaults.set(location.coordinate.latitude, forKey: "user_latitude_standard")
        standardDefaults.synchronize()
        
        print("✅ Saved location for widget: \(location.coordinate.latitude), \(location.coordinate.longitude)")
        
        // CRITICAL: Verify it was actually saved to SHARED container
        let verifyLat = sharedDefaults?.double(forKey: "user_latitude")
        let verifyLon = sharedDefaults?.double(forKey: "user_longitude")
        print("   Verified in SHARED: \(verifyLat ?? -999), \(verifyLon ?? -999)")
        
        // Check all keys in shared container
        if let dict = sharedDefaults?.dictionaryRepresentation() {
            print("   Shared container has \(dict.keys.count) total keys")
            let userKeys = dict.keys.filter { $0.hasPrefix("user_") || $0.hasPrefix("widget_") }
            print("   User/widget keys: \(userKeys.sorted())")
        }
    }

    func openAnalytics() async {
        if !allHourlyData.isEmpty {
            showingAnalytics = true
            return
        }
        
        uiState = .loading
        do {
            try await fetchExtendedHourlyData()
            uiState = .loaded
            showingAnalytics = true
        } catch {
            print("❌ Failed to fetch extended data for analytics: \(error.localizedDescription)")
            uiState = .error("Could not load the detailed forecast. Please try again.")
        }
    }
    
    func fetchExtendedHourlyData() async throws {
        guard locationManager.authorizationStatus != .denied else { return }
        guard let location = locationManager.location else { return }
        
        let fetchedData = try await weatherRepo.fetchExtendedForecast(
            for: location,
            units: settings.units.rawValue
        )
        
        self.allHourlyData = fetchedData
        applyHourlyAirQuality()

        // The per-hour AirNow values were computed for whichever hours were
        // known at the last refresh — cover the freshly fetched range too
        // (cached AirNow fetches, so this is cheap).
        let coordinate = location.coordinate
        Task { await self.refreshHourlyAirQuality(coordinate: coordinate) }
    }
    
    func runDepartureTimeOptimization() async {
        guard !routePoints.isEmpty, !allHourlyData.isEmpty else { return }
        
        // Prevent running if ride is in the past
        if rideDate < Date().addingTimeInterval(-3600) { return }
        
        let optimizer = DepartureTimeOptimizer(settings: settings)
        
        // Calculate a baseline duration
        let baseDuration: TimeInterval
        if let plan = advancedController?.pacingPlan {
            baseDuration = plan.totalTimeMinutes * 60
        } else {
            // Fallback estimation
            let dist = authoritativeRouteDistanceMeters ?? 0
            baseDuration = dist / averageSpeedMetersPerSecond
        }
        
        // Run optimization
        let results = await optimizer.findOptimalStartTimes(
            routePoints: routePoints,
            hourlyForecast: allHourlyData,
            baseStartTime: rideDate,
            baseDuration: baseDuration,
            routeDistanceMeters: authoritativeRouteDistanceMeters ?? 0
        )
        
        await MainActor.run {
            if !results.isEmpty {
                // Animate the results in
                withAnimation {
                    self.optimalStartTimes = results
                }
            }
        }
    }
    
    func calculateAndFetchWeather() async {
        guard !routePoints.isEmpty else { return }
        uiState = .loading
        processingStatus = "Calculating route waypoints..."
        weatherDataForRoute = []
        routeAirQuality = nil
        
        // Index-based sampling with exact along-route distances; scaled to
        // the provider's measured total when we have one so the analysis
        // total matches what Strava/Garmin state for the route.
        let samples = RouteSampler.samplePoints(
            from: self.routePoints,
            authoritativeTotal: authoritativeRouteDistanceMeters
        )
        print("✅ Index-based sampling generated \(samples.count) key points to fetch.")

        processingStatus = "Analyzing terrain and elevation..."
        await Task.yield()

        let adjustedSpeed = calculateAdjustedSpeed(baseSpeed: averageSpeedMetersPerSecond)

        processingStatus = "Calculating arrival times..."
        await Task.yield()

        let pointsWithETAs: [(coordinate: CLLocationCoordinate2D, distance: Double, eta: Date)]
        if adjustedSpeed > 0 {
            pointsWithETAs = samples.map { sample in
                (coordinate: sample.coordinate,
                 distance: sample.distance,
                 eta: rideDate.addingTimeInterval(sample.distance / adjustedSpeed))
            }
        } else {
            pointsWithETAs = []
        }
        
        var fetchedPoints: [RouteWeatherPoint] = []
        var lastSuccessfulWeather: DisplayWeatherModel? = nil
        
        processingStatus = "Fetching weather for \(pointsWithETAs.count) route points..."
        await Task.yield()
        
        for (index, point) in pointsWithETAs.enumerated() {
            processingStatus = "Fetching weather point \(index + 1) of \(pointsWithETAs.count)..."
            
            if let weatherPoint = await weatherRepo.fetchWeatherForRoutePoint(
                coordinate: point.coordinate,
                time: point.eta,
                distance: point.distance,
                units: self.settings.units.rawValue
            ) {
                fetchedPoints.append(weatherPoint)
                lastSuccessfulWeather = weatherPoint.weather
            } else {
                if let lastWeather = lastSuccessfulWeather {
                    fetchedPoints.append(
                        RouteWeatherPoint(
                            coordinate: point.coordinate,
                            distance: point.distance,
                            eta: point.eta,
                            weather: lastWeather
                        )
                    )
                } else {
                    processingStatus = ""
                    uiState = .error("Failed to fetch initial weather data for the route.")
                    return
                }
            }
        }
        
        processingStatus = "Finalizing forecast..."
        await Task.yield()
        
        self.weatherDataForRoute = fetchedPoints.sorted { $0.distance < $1.distance }
        self.processingStatus = ""
        self.uiState = .loaded

        await updateRouteAirQuality()

        await runDepartureTimeOptimization()
    }

    /// Route air quality for the planned ride window, sourced by
    /// `AirQualityManager` (AirNow first, OpenWeather model fallback).
    /// Failures never block the route forecast (summary just stays nil).
    private func updateRouteAirQuality() async {
        routeAirQuality = nil
        guard let startCoordinate = routePoints.first ?? weatherDataForRoute.first?.coordinate,
              let finishETA = weatherDataForRoute.last?.eta else { return }

        routeAirQuality = await AirQualityManager.shared.routeAirQuality(
            startCoordinate: startCoordinate,
            windowStart: rideDate,
            windowEnd: finishETA
        )
    }

    private var currentAirQualityTask: Task<Void, Never>? = nil

    /// Kicks off a current-conditions AQI refresh, cancelling any in-flight
    /// one so a slow older response can never overwrite a newer result
    /// (pull-to-refresh racing the toolbar refresh, or a location change
    /// mid-request).
    private func scheduleCurrentAirQualityUpdate(location: CLLocation, fallbackComponents: PollutionComponents?) {
        currentAirQualityTask?.cancel()
        currentAirQualityTask = Task { [weak self] in
            await self?.updateCurrentAirQuality(location: location, fallbackComponents: fallbackComponents)
        }
    }

    /// Current-conditions AQI for the Live Weather screen, sourced by
    /// `AirQualityManager`. A cancelled refresh publishes nothing, so a slow
    /// stale response can never overwrite a newer result.
    private func updateCurrentAirQuality(location: CLLocation, fallbackComponents: PollutionComponents?) async {
        let result = await AirQualityManager.shared.currentAirQuality(
            location: location,
            fallbackComponents: fallbackComponents
        )
        guard !Task.isCancelled else { return }
        currentAirQuality = result
        refreshSummaryAirQuality(with: result)
        await refreshHourlyAirQuality(coordinate: location.coordinate)
    }

    /// Computes per-hour official AQI for every displayed forecast hour
    /// (8-hour cards + extended analytics range) and stamps it onto the hour
    /// models so comfort scoring and analytics read EPA values.
    private func refreshHourlyAirQuality(coordinate: CLLocationCoordinate2D) async {
        let hourDates = Set(hourlyForecast.map(\.date)).union(allHourlyData.map(\.date))
        let hourly = await AirQualityManager.shared.hourlyAirQuality(
            hours: Array(hourDates),
            coordinate: coordinate
        )
        guard !Task.isCancelled else { return }
        hourlyAirQuality = hourly
        applyHourlyAirQuality()
    }

    /// `HourlyForecast.aqi` carries the US EPA AQI (0–500): the hour's own
    /// AirNow value when known, else the current reading.
    private func applyHourlyAirQuality() {
        let fallback = currentAirQuality?.aqi
        func stamped(_ hours: [HourlyForecast]) -> [HourlyForecast] {
            hours.map { hour in
                var updated = hour
                updated.aqi = hourlyAirQuality[hour.date]?.aqi ?? fallback
                return updated
            }
        }
        hourlyForecast = stamped(hourlyForecast)
        allHourlyData = stamped(allHourlyData)
    }

    /// Patches the saved watch/widget summary with the freshly resolved AQI.
    /// The summary is written during weather processing, before the AirNow
    /// fetch resolves, so the initial write carries the previous value (or
    /// nil on first launch); this keeps the cross-target payload current.
    private func refreshSummaryAirQuality(with airQuality: CurrentAirQuality?) {
        guard var summary = UserDefaultsManager.shared.loadWeatherSummary() else { return }
        summary.aqi = airQuality?.aqi
        summary.aqiSeverity = airQuality?.category.severityRank
        UserDefaultsManager.shared.saveWeatherSummary(summary)
    }

    private func calculateAdjustedSpeed(baseSpeed: Double) -> Double {
        var adjustedSpeed = baseSpeed
        if settings.considerElevation, let analysis = self.elevationAnalysis, analysis.hasActualData {
            let totalDistanceMeters = calculateTotalDistance(routePoints)
            if totalDistanceMeters > 0 {
                let gainPerKm = (analysis.totalGain / totalDistanceMeters) * 1000
                let penaltyFactor = 1.0 - (gainPerKm / 10.0) * 0.03
                adjustedSpeed -= (0.3 * analysis.totalGain/100/3)
                print(String(format: "🏔️ Elevation Penalty Applied. Speed adjusted by %.2f%%", (1 - penaltyFactor) * 100))
            }
        }
        if settings.includeRestStops {
            let restStopFactor = 1.0 - (Double(settings.restStopCount) * 0.02)
            adjustedSpeed *= restStopFactor
            print("🛑 Rest Stop Penalty Applied.")
        }
        return adjustedSpeed
    }
    
    private func calculateTotalDistance(_ points: [CLLocationCoordinate2D]) -> Double {
        guard points.count > 1 else { return 0 }
        var totalDistance: Double = 0
        for i in 1..<points.count {
            let location1 = CLLocation(latitude: points[i - 1].latitude, longitude: points[i - 1].longitude)
            let location2 = CLLocation(latitude: points[i].latitude, longitude: points[i].longitude)
            totalDistance += location2.distance(from: location1)
        }
        return totalDistance
    }
    
    func centerMapOnRoute(_ cameraPosition: inout MapCameraPosition) {
        guard !routePoints.isEmpty else { return }
        let coords = routePoints
        let minLat = coords.map(\.latitude).min() ?? 0
        let maxLat = coords.map(\.latitude).max() ?? 0
        let minLon = coords.map(\.longitude).min() ?? 0
        let maxLon = coords.map(\.longitude).max() ?? 0
        
        let center = CLLocationCoordinate2D(latitude: (minLat+maxLat)/2, longitude: (minLon+maxLon)/2)
        let span = MKCoordinateSpan(latitudeDelta: max(abs(maxLat-minLat)*1.3, 0.01),
                                    longitudeDelta: max(abs(maxLon-minLon)*1.3, 0.01))
        cameraPosition = .region(MKCoordinateRegion(center: center, span: span))
    }
    
    private func processWeatherData(current: CurrentWeatherResponse, forecast: OneCallResponse) async {
        // Only update locationName if current response has a valid name (e.g. from OpenWeather)
        // If empty (e.g. from Apple), we rely on CityNameResolver which is already running
        if !current.name.isEmpty && current.name != "Unknown Location" { 
            locationName = current.name 
        }

        // 1. PROCESS ALERTS - Now handling multiple alerts
        if let alerts = forecast.alerts, !alerts.isEmpty {
            print("🌦️ Processing \(alerts.count) alerts")
            self.weatherAlerts = alerts.map { alertData in
                let severity: WeatherAlert.Severity
                let eventLower = alertData.event.lowercased()
                
                if eventLower.contains("warning") { severity = .severe }
                else if eventLower.contains("watch") { severity = .warning }
                else { severity = .advisory }
                
                return WeatherAlert(
                    message: alertData.event,
                    description: alertData.description,
                    severity: severity
                )
            }
            print("🌦️ weatherAlerts array now has \(self.weatherAlerts.count) alerts")
            
            // Trigger haptic feedback for severe alerts
            if let mostSevere = self.weatherAlerts.sorted(by: { $0.severity.rawValue < $1.severity.rawValue }).first {
                if mostSevere.severity == .severe {
                    hapticsManager.triggerWarning()
                }
                PhoneSessionManager.shared.updateAlert(mostSevere)
            }
        } else {
            print("🌦️ No alerts in forecast, clearing weatherAlerts array")
            self.weatherAlerts = []
            PhoneSessionManager.shared.updateAlert(nil)
        }

        let rideTimestamp = rideDate.timeIntervalSince1970
        let nowTimestamp = Date().timeIntervalSince1970
        let allData = forecast.hourly
        
        if abs(rideTimestamp - nowTimestamp) < 600 {
            displayWeather = WeatherMapper.mapCurrentToDisplayModel(current)
            if let startIndex = allData.firstIndex(where: { $0.dt > nowTimestamp }) {
                let upcomingHours = allData.dropFirst(startIndex).prefix(8)
                hourlyForecast = upcomingHours.map { WeatherMapper.mapForecastItemToUIModel($0) }
            }
        } else {
            guard let targetHour = allData.min(by: { abs($0.dt - rideTimestamp) < abs($1.dt - rideTimestamp) }) else {
                displayWeather = WeatherMapper.mapCurrentToDisplayModel(current)
                hourlyForecast = []
                return
            }
            displayWeather = WeatherMapper.mapForecastItemToDisplayModel(targetHour)
            if let startIndex = allData.firstIndex(where: { $0.dt == targetHour.dt }) {
                hourlyForecast = allData.dropFirst(startIndex+1).prefix(8).map { WeatherMapper.mapForecastItemToUIModel($0) }
            }
        }
        
        // Map your existing hourlyForecast to the new ForecastHour format
        // CRITICAL: Ensure we start from the current hour for the Watch summary
        let now = Date()
        let summaryHourly = allData
            .filter { $0.dt > now.timeIntervalSince1970 - 1800 } // Keep current hour
            .prefix(8)
            .map { forecast in
                let heatIndex = HeatIndexCalculator.reading(temperature: forecast.temp, humidity: forecast.humidity, units: settings.units)
                return ForecastHour(
                    time: Date(timeIntervalSince1970: forecast.dt),
                    temp: Int(forecast.temp),
                    feelsLike: Int(forecast.feelsLike),
                    windSpeed: Int(forecast.windSpeed),
                    icon: WeatherMapper.mapIcon(from: forecast.weather.first?.icon ?? "01d"),
                    heatIndex: heatIndex.map { Int($0.value.rounded()) },
                    heatIndexSeverity: heatIndex.map { $0.category.severityRank }
                )
            }

        // Save Summary for Widget
        // This takes the current weather and saves it to the App Group
        let currentHeatIndex = HeatIndexCalculator.reading(temperature: current.main.temp, humidity: current.main.humidity, units: settings.units)
        let summary = SharedWeatherSummary(
            temperature: Int(current.main.temp),
            feelsLike: Int(current.main.feelsLike),
            conditionIcon: current.weather.first?.icon ?? "sun.max",
            windSpeed: Int(current.wind.speed),
            windDirection: getCardinalDirection(Double(current.wind.deg)),
            pop: Int((forecast.hourly.first?.pop ?? 0) * 100),
            generatedAt: Date(),
            alertSeverity: self.weatherAlerts.first?.severity.rawValue,
            hourlyForecast: summaryHourly,
            nextHourSummary: displayWeather?.nextHourSummary,
            heatIndex: currentHeatIndex.map { Int($0.value.rounded()) },
            heatIndexSeverity: currentHeatIndex.map { $0.category.severityRank },
            // Best effort at write time — the AirNow fetch resolves later and
            // patches the saved summary via refreshSummaryAirQuality(with:).
            aqi: currentAirQuality?.aqi,
            aqiSeverity: currentAirQuality?.category.severityRank
        )

        UserDefaultsManager.shared.saveWeatherSummary(summary)
    }
    
    // MARK: - Advanced Pacing Methods
    
    func generateAdvancedCyclingPlan(
        strategy: PacingStrategy = .balanced,
        startTime: Date? = nil
    ) async {
        await MainActor.run {
            guard !weatherDataForRoute.isEmpty else {
                advancedPlanError = "No route data available. Import a route first."
                return
            }
            
            guard settings.speedCalculationMethod == .powerBased else {
                advancedPlanError = "Enable power-based analysis in settings first."
                return
            }
            
            isGeneratingAdvancedPlan = true
            advancedPlanError = nil
            pacingGenerationStatus = "Analyzing route segments..."
        }
        
        // This pulls the combined logic of TSB + Sleep Debt
        let readinessFactor = await MainActor.run {
            return TrainingLoadManager.shared.getCurrentReadinessFactor()
        }
        
        // ✅ CRITICAL: Longer delay to ensure UI updates before heavy work
        try? await Task.sleep(nanoseconds: 300_000_000) // 0.3 seconds
        
        // Create controller if needed
        if advancedController == nil {
            await MainActor.run {
                advancedController = AdvancedCyclingController(settings: settings)
            }
        }
        
        guard let controller = advancedController else {
            await MainActor.run {
                isGeneratingAdvancedPlan = false
                pacingGenerationStatus = ""
            }
            return
        }
        
        await MainActor.run {
            if readinessFactor < 0.98 {
                pacingGenerationStatus = "Adapting plan for fatigue (\(Int(readinessFactor * 100))% capacity)..."
            } else {
                pacingGenerationStatus = "Optimizing for \(strategy.description) strategy..."
            }
            print(pacingGenerationStatus)
        }
        
        guard let powerAnalysis = getPowerAnalysisResult() else {
            await MainActor.run {
                advancedPlanError = "Could not generate power analysis for the route."
                isGeneratingAdvancedPlan = false
                pacingGenerationStatus = ""
            }
            return
        }
        
        self.lastPowerAnalysis = powerAnalysis
        debugPowerAnalysis(powerAnalysis)
        
        await MainActor.run {
            pacingGenerationStatus = "Optimizing for \(strategy.description) strategy..."
        }
        
        // Determine the correct start time
        let planStartTime = startTime ?? rideDate
        
        // Do the heavy work here - this is what takes time
        await controller.generateAdvancedRacePlan(
            from: powerAnalysis,
            strategy: strategy,
            fuelingPreferences: settings.fuelingPreferences,
            startTime: planStartTime,
            routeName: self.routeDisplayName,
            readinessFactor: readinessFactor
        )
        
        await MainActor.run {
            isGeneratingAdvancedPlan = false
            pacingGenerationStatus = ""
            print("✅ Plan generated with \(controller.pacingPlan?.segments.count ?? 0) segments")
        }
    }
    
    private func debugPowerAnalysis(_ analysis: PowerRouteAnalysisResult) {
        print("🔍 POWER ANALYSIS DEBUG:")
        print("   Total segments: \(analysis.segments.count)")
        print("   Total time: \(String(format: "%.1f", analysis.totalTimeSeconds/3600))h")
        print("   Avg speed: \(String(format: "%.1f", analysis.averageSpeedMps * 3.6))km/h")
        
        let totalElevationGain = analysis.segments.reduce(0.0) { result, segment in
            return result + max(0, segment.elevationGrade * segment.distanceMeters)
        }
        
        print("   Total elevation gain: \(Int(totalElevationGain))m")
        
        let powerStats = analysis.segments.map { $0.powerRequired }
        let minPower = powerStats.min() ?? 0
        let maxPower = powerStats.max() ?? 0
        let avgPower = powerStats.reduce(0, +) / Double(powerStats.count)
        
        print("   Power range: \(Int(minPower))W - \(Int(maxPower))W (avg \(Int(avgPower))W)")
        
        let steepSegments = analysis.segments.filter { abs($0.elevationGrade) > 0.08 }
        print("   Steep segments (>8%): \(steepSegments.count)")
        
        let lowPowerSegments = analysis.segments.filter { $0.powerRequired < 100 }
        print("   Low power segments (<100W): \(lowPowerSegments.count)")
        
        if lowPowerSegments.count > analysis.segments.count / 2 {
            print("⚠️ WARNING: Too many low power segments - check your power calculation!")
        }
        
        print("\n🔋 First 5 segments detail:")
        for (index, segment) in analysis.segments.prefix(5).enumerated() {
            print("   \(index + 1): \(Int(segment.distanceMeters))m, \(String(format: "%.1f", segment.elevationGrade * 100))%, \(Int(segment.powerRequired))W")
        }
    }
    func clearAdvancedPlan() {
        advancedController = nil
        powerAnalysisResult = nil
        elevationAnalysis = nil
        print("🔄 Cleared pacing plan and power analysis")
    }
    
    // MARK: - Widget Helpers
    private func getCardinalDirection(_ degrees: Double) -> String {
        let directions = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let index = Int((degrees + 22.5) / 45.0) & 7
        return directions[index]
    }
}

// MARK: - Power Analysis Integration

extension WeatherViewModel {
    var isPowerBasedAnalysisEnabled: Bool {
        settings.speedCalculationMethod == .powerBased
    }
    
    func getPowerAnalysisResult() -> PowerRouteAnalysisResult? {
        if let cachedResult = self.powerAnalysisResult {
            return cachedResult
        }
        
        guard isPowerBasedAnalysisEnabled, !weatherDataForRoute.isEmpty else {
            return nil
        }
        
        print("⚡️ Performing one-time power analysis...")
        let engine = PowerRouteAnalyticsEngine(
            weatherPoints: weatherDataForRoute,
            settings: settings,
            elevationAnalysis: elevationAnalysis
        )
        let result = engine.analyzePowerBasedRoute()
        
        DispatchQueue.main.async {
            self.powerAnalysisResult = result
        }
        
        return result
    }
    
    func recalculateWithNewSettings() {
        if !weatherDataForRoute.isEmpty {
            Task {
                await calculateAndFetchWeather()
            }
        }
    }
    
    func clearRoute() {
        routePoints.removeAll()
        weatherDataForRoute.removeAll()
        routeAirQuality = nil
        enhancedRoutePoints.removeAll()
        routeIntelligenceResult = nil
        lastImportedFileName = ""
        authoritativeRouteDistanceMeters = nil
        importedRouteDisplayName = "" // Explicitly reset the imported name
        importSource = nil
        // Reset any other route-related state
    }
}
// MARK: - WeatherViewModel Route Import Update

extension WeatherViewModel {
    
    /// Call this after importing a route to prepare for FIT export and generate summary
    func finalizeRouteImport() async {
        await buildEnhancedRoutePoints()
        
        // Generate intelligence summary for the new route
        if !routePoints.isEmpty {
            let totalDist = authoritativeRouteDistanceMeters ?? calculateTotalDistance(routePoints)
            let totalGain = elevationAnalysis?.totalGain ?? 0.0
            
            let result = await RouteIntelligenceEngine.shared.generateSummary(
                coordinates: routePoints,
                distance: totalDist,
                elevationGain: totalGain,
                startCoord: routePoints.first,
                endCoord: routePoints.last
            )
            
            await MainActor.run {
                self.routeIntelligenceResult = result
                print("✅ Generated Route Intelligence Summary: \(result.summary)")
            }
        }
    }
}

extension WeatherViewModel {
    
    /// Builds enhanced route points in background to keep UI responsive
    func buildEnhancedRoutePoints() async {
        // 1. Capture data LOCALLY on the Main Thread before detaching
        let rawPoints = self.routePoints
        let localElevationAnalysis = self.elevationAnalysis // Capture copy here
        
        // 2. Run heavy calculation in a detached task (Background Thread)
        let enhanced = await Task.detached(priority: .userInitiated) {
            var points: [EnhancedRoutePoint] = []
            var cumulativeDistance = 0.0
            var previousCoordinate: CLLocationCoordinate2D?
            
            for coordinate in rawPoints {
                if let prevCoord = previousCoordinate {
                    let loc1 = CLLocation(latitude: prevCoord.latitude, longitude: prevCoord.longitude)
                    let loc2 = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
                    cumulativeDistance += loc2.distance(from: loc1)
                }
                
                // Use the LOCAL copy, not self.elevationAnalysis
                let elevation = await localElevationAnalysis?.elevation(at: cumulativeDistance)
                
                points.append(EnhancedRoutePoint(
                    coordinate: coordinate,
                    elevation: elevation,
                    distance: cumulativeDistance,
                    timestamp: nil
                ))
                
                previousCoordinate = coordinate
            }
            return points
        }.value
        
        // 3. Update UI on Main Actor
        self.enhancedRoutePoints = enhanced
        print("✅ Built \(enhanced.count) enhanced route points (Async)")
    }
    
    /// Builds enhanced route points from basic coordinates and elevation data
    /*    func buildEnhancedRoutePoints() {
     guard !routePoints.isEmpty else {
     enhancedRoutePoints = []
     return
     }
     
     var enhanced: [EnhancedRoutePoint] = []
     var cumulativeDistance = 0.0
     var previousCoordinate: CLLocationCoordinate2D?
     
     for (index, coordinate) in routePoints.enumerated() {
     // Calculate distance
     if let prevCoord = previousCoordinate {
     let location1 = CLLocation(latitude: prevCoord.latitude, longitude: prevCoord.longitude)
     let location2 = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
     cumulativeDistance += location2.distance(from: location1)
     }
     
     // Get elevation from elevation analysis if available
     let elevation = elevationAnalysis?.elevation(at: cumulativeDistance)
     
     // Create enhanced point
     let enhancedPoint = EnhancedRoutePoint(
     coordinate: coordinate,
     elevation: elevation,
     distance: cumulativeDistance,
     timestamp: nil
     )
     
     enhanced.append(enhancedPoint)
     previousCoordinate = coordinate
     }
     
     self.enhancedRoutePoints = enhanced
     print("✅ Built \(enhanced.count) enhanced route points")
     }*/
    
    /// Export Garmin Course FIT file with power targets
    func exportGarminCourseFIT() async throws -> URL? {
        // Build enhanced points if not already done
        if enhancedRoutePoints.isEmpty {
            await buildEnhancedRoutePoints()
        }
        
        guard let controller = advancedController,
              let pacing = self.finalPacingPlan, // Grabs the FINAL adjusted plan
              !enhancedRoutePoints.isEmpty else {
            throw GarminCourseFitGenerator.CourseExportError.invalidData("Missing required data")
        }
        
        // Generate the course name
        let courseName = generateExportFilename(
            baseName: routeDisplayName,
            suffix: "",
            extension: ""
        ).replacingOccurrences(of: "_", with: " ")
        
        // Generate FIT data
        let fitData = try controller.generateGarminCourseFIT(
            pacingPlan: pacing, // Pass the adjusted plan in
            routePoints: enhancedRoutePoints,
            courseName: courseName
        )
        
        guard let data = fitData else {
            throw GarminCourseFitGenerator.CourseExportError.fitSDKError("Failed to generate FIT data")
        }
        
        // Write to temporary file
        let tempDir = FileManager.default.temporaryDirectory
        let filename = generateExportFilename(
            baseName: routeDisplayName,
            suffix: "course-power",
            extension: "fit"
        )
        let tempFile = tempDir.appendingPathComponent(filename)
        
        try data.write(to: tempFile)
        
        print("✅ Garmin Course FIT exported: \(tempFile.lastPathComponent)")
        
        return tempFile
    }
}
