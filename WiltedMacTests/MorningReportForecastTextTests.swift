import XCTest
@testable import WiltedMac
@testable import WiltedWeather

final class MorningReportForecastTextTests: XCTestCase {
    func testDropsWindSpeedAndGustSentence() {
        let cases: [(label: String, period: NWSForecastPeriod, spoken: String)] = [
            ("wind speed and gust sentence is dropped",
             forecast(detailed: "Sunny, with a high near 45. Northwest wind 10 to 15 mph, with gusts as high as 25 mph."),
             "Sunny, with a high near 45."),
            ("leading wind character is kept without speeds",
             forecast(detailed: "Breezy, with a west wind 15 to 20 mph, with gusts as high as 30 mph."),
             "Breezy."),
            ("the temperature is kept when wind shares its sentence",
             forecast(detailed: "Mostly sunny, with a high near 45 and a northwest wind 10 to 15 mph. Wind chill values as low as 30."),
             "Mostly sunny, with a high near 45. Wind chill values as low as 30."),
            ("a wind-only sentence leaves no fragment",
             forecast(detailed: "Cloudy, with a low around 28. Light and variable wind becoming west around 6 mph.",
                      isDaytime: false),
             "Cloudy, with a low around 28."),
            ("wind chill and precipitation chance are kept",
             forecast(detailed: "A chance of rain before 2pm. Wind chill values as low as 20. Northwest wind 10 to 15 mph."),
             "A chance of rain before 2pm. Wind chill values as low as 20."),
            ("wind character is added from the short forecast",
             forecast(short: "Windy", detailed: "Mostly cloudy, with a low around 34.", isDaytime: false),
             "Mostly cloudy, with a low around 34. Windy."),
            ("empty details fall back to the short forecast and a high",
             forecast(short: "Sunny", detailed: ""),
             "Sunny, high near 45."),
            ("empty details fall back to the short forecast and a low",
             forecast(short: "Clear", detailed: "", isDaytime: false, temperature: 32),
             "Clear, low near 32."),
        ]
        for c in cases {
            XCTAssertEqual(MorningReportForecastText.spokenForecast(c.period), c.spoken, "[\(c.label)]")
        }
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
