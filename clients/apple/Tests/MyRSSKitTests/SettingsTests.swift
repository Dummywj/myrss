import Foundation
import Testing
@testable import MyRSSKit

let settingsJSON = #"{"refresh_enabled":true,"daily_refresh_time":"03:00","timezone":"UTC"}"#

@Suite("Schedule settings drafts and server validation")
@MainActor
struct SettingsTests {
    @Test func unchangedSaveDoesNotSendRequest() async {
        let fixture = HTTPFixture { _ in json(200, settingsJSON) }
        defer { fixture.close() }
        let model = SettingsModel(client: fixture.client)
        await model.load()
        #expect(!model.hasChanges)
        #expect(!model.canSave)
        #expect(await model.save())
        #expect(fixture.requests.count == 1)
    }

    @Test func patchOnlyChangedFieldAndUseServerSnapshot() async throws {
        let fixture = HTTPFixture { request in
            #expect(request.url?.path == "/api/v1/settings")
            if request.httpMethod == "GET" { return json(200, settingsJSON) }
            #expect(request.httpMethod == "PATCH")
            let fields = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            #expect(fields.count == 1 && fields["refresh_enabled"] as? Bool == false)
            return json(200, #"{"refresh_enabled":false,"daily_refresh_time":"04:30","timezone":"Asia/Shanghai"}"#)
        }
        defer { fixture.close() }
        let model = SettingsModel(client: fixture.client)
        await model.load()
        model.refreshEnabled = false
        #expect(await model.save())
        #expect(model.dailyRefreshTime == "04:30" && model.timezone == "Asia/Shanghai")
        #expect(!model.refreshEnabled && !model.hasChanges && model.didSave && !model.isSaving)
        #expect(fixture.requests.count == 2)
    }

    @Test func timeAndZonePatchNeverSendNullOrUntouchedSwitch() async throws {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "GET" { return json(200, settingsJSON) }
            let fields = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
            #expect(fields == ["daily_refresh_time": "23:59", "timezone": "America/Los_Angeles"])
            return json(200, #"{"refresh_enabled":true,"daily_refresh_time":"23:59","timezone":"America/Los_Angeles"}"#)
        }
        defer { fixture.close() }
        let model = SettingsModel(client: fixture.client)
        await model.load()
        model.dailyRefreshTime = "23:59"
        model.timezone = "America/Los_Angeles"
        #expect(await model.save())
    }

    @Test(arguments: ["invalid_timezone", "field", "body"])
    func serverRejectsLocallyValidZoneAndRetainsDraft(_ shape: String) async {
        let posts = RequestCounter()
        let fixture = HTTPFixture { request in
            if request.httpMethod == "GET" { return json(200, settingsJSON) }
            if posts.next() == 1 {
                if shape == "invalid_timezone" { return json(422, problem(422, code: shape, detail: "untrusted detail")) }
                let field = shape == "field" ? "body.timezone" : "body"
                return json(422, #"{"code":"validation_error","errors":[{"field":"\#(field)","code":"value_error","message":"untrusted message"}]}"#)
            }
            return json(200, #"{"refresh_enabled":true,"daily_refresh_time":"08:00","timezone":"Asia/Shanghai"}"#)
        }
        defer { fixture.close() }
        let model = SettingsModel(client: fixture.client)
        await model.load()
        model.timezone = "Asia/Shanghai" // Foundation accepts it; server remains authoritative.
        model.dailyRefreshTime = "08:00"
        #expect(model.validationMessage == nil)
        #expect(!(await model.save()))
        #expect(model.saved?.timezone == "UTC")
        #expect(model.timezone == "Asia/Shanghai" && model.dailyRefreshTime == "08:00" && model.hasChanges)
        #expect(model.message?.contains("时区") == true)
        #expect(model.message?.contains("untrusted") == false)
        #expect(!model.isSaving && model.canSave)
        #expect(await model.save())
        #expect(model.didSave && !model.hasChanges)
    }

    @Test(arguments: ["00:00", "00:59", "12:00", "23:59"])
    func acceptsTimeBoundaries(_ value: String) { #expect(SettingsModel.isValidTime(value)) }

    @Test(arguments: ["24:00", "23:60", "-1:00", "0:00", "00:0", "12:00:00", " 03:00", "03:00\n", "０３:００", ""])
    func rejectsMalformedTime(_ value: String) { #expect(!SettingsModel.isValidTime(value)) }

    @Test func invalidLocalDraftNeverSendsAndCanBeCorrected() async {
        let fixture = HTTPFixture { _ in json(200, settingsJSON) }
        defer { fixture.close() }
        let model = SettingsModel(client: fixture.client)
        await model.load()
        model.dailyRefreshTime = "24:00"
        #expect(!(await model.save()))
        model.dailyRefreshTime = "03:00"
        model.timezone = "Invalid/Timezone"
        #expect(!(await model.save()))
        #expect(fixture.requests.count == 1)
        #expect(model.message?.contains("IANA") == true)
        #expect(SettingsModel.timezones(matching: "los_angeles").contains("America/Los_Angeles"))
    }

    @Test func failedLoadAndNetworkSaveHaveBoundedLoadingAndRetry() async {
        let attempts = RequestCounter()
        let fixture = HTTPFixture { _ in
            if attempts.next() <= 2 { return json(503, problem(503, code: "internal_error", detail: "hidden internals")) }
            return json(200, settingsJSON)
        }
        defer { fixture.close() }
        let model = SettingsModel(client: fixture.client)
        await model.load()
        #expect(!model.isLoading && model.saved == nil && model.message != nil)
        #expect(model.message?.contains("hidden") == false)
        await model.load()
        await model.load()
        #expect(model.saved != nil && model.message == nil)
    }
}
