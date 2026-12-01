import XCTest
@testable import WiltedMac
@testable import WiltedWeather

final class MorningReportForecastTextTests: XCTestCase {
    func testDropsWindSpeedAndGustSentence() {
        let period = forecast(
            detailed: "Sunny, with a high near 45. Northwest wind 10 to 15 mph, with gusts as high as 25 mph."
        )

        XCTAssertEqual(MorningReportForecastText.spokenForecast(period), "Sunny, with a high near 45.")
    }

    func testKeepsLeadingWindCharacterWithoutSpeeds() {
        let period = forecast(
            detailed: "Breezy, with a west wind 15 to 20 mph, with gusts as high as 30 mph."
        )

        XCTAssertEqual(MorningReportForecastText.spokenForecast(period), "Breezy.")
    }

    func testKeepsTheTemperatureWhenWindSharesItsSentence() {
        let period = forecast(
            detailed: "Mostly sunny, with a high near 45 and a northwest wind 10 to 15 mph. Wind chill values as low as 30."
        )

        XCTAssertEqual(
            MorningReportForecastText.spokenForecast(period),
            "Mostly sunny, with a high near 45. Wind chill values as low as 30."
        )
    }

    func testDropsAWindOnlySentenceWithoutLeavingAFragment() {
        let period = forecast(detailed: "Cloudy, with a low around 28. Light and variable wind becoming west around 6 mph.",
                              isDaytime: false)

        XCTAssertEqual(MorningReportForecastText.spokenForecast(period), "Cloudy, with a low around 28.")
    }

    func testKeepsWindChillAndPrecipitationChance() {
        let period = forecast(
            detailed: "A chance of rain before 2pm. Wind chill values as low as 20. Northwest wind 10 to 15 mph."
        )

        XCTAssertEqual(
            MorningReportForecastText.spokenForecast(period),
            "A chance of rain before 2pm. Wind chill values as low as 20."
        )
    }

    func testAddsWindCharacterFromShortForecast() {
        let period = forecast(
            short: "Windy",
            detailed: "Mostly cloudy, with a low around 34.",
            isDaytime: false
        )

        XCTAssertEqual(
            MorningReportForecastText.spokenForecast(period),
            "Mostly cloudy, with a low around 34. Windy."
        )
    }

    func testFallsBackToShortForecastAndHighOrLowWhenDetailsAreEmpty() {
        XCTAssertEqual(
            MorningReportForecastText.spokenForecast(forecast(short: "Sunny", detailed: "")),
            "Sunny, high near 45."
        )
        XCTAssertEqual(
            MorningReportForecastText.spokenForecast(
                forecast(short: "Clear", detailed: "", isDaytime: false, temperature: 32)
            ),
            "Clear, low near 32."
        )
    }

    private func forecast(
        short: String = "Sunny",
        detailed: String,
        isDaytime: Bool = true,
        temperature: Int = 45
    ) -> NWSForecastPeriod {
        NWSForecastPeriod(
            name: isDaytime ? "Today" : "Tonight",
            temperature: temperature,
            temperatureUnit: "F",
            shortForecast: short,
            detailedForecast: detailed,
            isDaytime: isDaytime
        )
    }
}
