//
//  analyticsTests.swift
//  analyticsTests
//
//  Created by Valentin  on 06/09/2022.
//

import XCTest
@testable import ReelevantAnalytics
import Swifter

final class ReelevantAnalyticsTests: XCTestCase {

    override func setUpWithError() throws {
        ReelevantAnalytics.clearStorage()
    }

    override func tearDownWithError() throws {
        ReelevantAnalytics.clearStorage()
    }

    func testSendPageViewAndProductPage() throws {
        // Init the SDK
        let config = ReelevantAnalytics.Configuration(companyId: "foo", datasourceId: "bar")
        config.endpoint = "http://localhost:9080/receive"
        let sdk = ReelevantAnalytics.SDK(configuration: config)
        let event = ReelevantAnalytics.EventBuilder.page_view(labels: [:])
        
        // Create a local HTTP server to receive events
        let server = HttpServer()
        
        var exp = expectation(description: "Receiving a request")
        var receivedRequest: HttpRequest? = nil
        server["/receive"] = { request in
            receivedRequest = request
            exp.fulfill()
            return .ok(.text("OK"))
        }
        try server.start(9080)
        
        // Send the page_view event
        sdk.send(event: event)
        
        // Wait for a request and then assert
        waitForExpectations(timeout: 3)
        
        var data = Data(receivedRequest!.body)
        var decoder = JSONDecoder()
        var receivedEvent = try decoder.decode(ReelevantAnalytics.BuiltEvent.self, from: data)
        XCTAssertEqual(receivedEvent.name, "page_view")
        XCTAssertEqual(receivedEvent.key, "foo")
        XCTAssertEqual(receivedEvent.url, "unknown")
        XCTAssertEqual(receivedEvent.v, 1)
        XCTAssertEqual(receivedEvent.data.count, 0)
        XCTAssertNil(receivedEvent.clientId)
        XCTAssertNotNil(receivedEvent.tmpId)
        let userTmpId = receivedEvent.tmpId
        XCTAssertNotNil(receivedEvent.eventId)
        let firstEventId = receivedEvent.eventId

        // Identify
        exp = expectation(description: "Receiving identify request")
        sdk.setUser(userId: "my-user")
        waitForExpectations(timeout: 3)
        // Ensure we doesn't send a 2nd req with the same user
        sdk.setUser(userId: "my-user")
        
        exp = expectation(description: "Receiving a second request")
        // Wait for a request and then assert
        let secondEvent = ReelevantAnalytics.EventBuilder.product_page(productId: "my-product-id", labels: ["lang": "en_US"])
        sdk.setCurrentURL(url: "https://reelevant.com/my-product-id")
        sdk.send(event: secondEvent)
        waitForExpectations(timeout: 3)
        
        data = Data(receivedRequest!.body)
        decoder = JSONDecoder()
        receivedEvent = try decoder.decode(ReelevantAnalytics.BuiltEvent.self, from: data)
        XCTAssertEqual(receivedEvent.name, "product_page")
        XCTAssertEqual(receivedEvent.key, "foo")
        XCTAssertEqual(receivedEvent.url, "https://reelevant.com/my-product-id")
        XCTAssertEqual(receivedEvent.v, 1)
        XCTAssert(receivedEvent.data.keys.sorted().elementsEqual(["lang", "ids"].sorted()), receivedEvent.data.keys.joined(separator: ","))
        XCTAssert(receivedEvent.data["lang"]! == ReelevantAnalytics.DataValue.init(string: "en_US"))
        XCTAssert(receivedEvent.data["ids"]! == ReelevantAnalytics.DataValue.init(array: ["my-product-id"]))
        XCTAssertEqual(receivedEvent.clientId, "my-user")
        XCTAssertEqual(receivedEvent.tmpId, userTmpId)
        XCTAssertNotNil(receivedEvent.eventId)
        XCTAssertNotEqual(receivedEvent.tmpId, firstEventId)
        
        server.stop()
    }
    
    func testFailQueueIsCappedAndDropsOldestEvents() throws {
        let config = ReelevantAnalytics.Configuration(companyId: "foo", datasourceId: "bar")
        let sdk = ReelevantAnalytics.SDK(configuration: config)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for index in 0..<150 {
            let event = ReelevantAnalytics.BuiltEvent(
                key: "foo",
                name: "page_view",
                url: "unknown",
                tmpId: "tmp-id",
                clientId: nil,
                data: [:],
                eventId: "event-\(index)"
            )
            sdk.pushToFailQueue(data: try encoder.encode(event))
        }

        let queue = UserDefaults.standard.array(forKey: "fail-queue") as? [Data]
        XCTAssertEqual(queue?.count, 100)

        let firstEvent = try decoder.decode(ReelevantAnalytics.BuiltEvent.self, from: queue![0])
        let lastEvent = try decoder.decode(ReelevantAnalytics.BuiltEvent.self, from: queue![99])
        XCTAssertEqual(firstEvent.eventId, "event-50")
        XCTAssertEqual(lastEvent.eventId, "event-149")
    }

    func testFailQueueCapDropsOldestRetriedEventBeforeNewerEvents() throws {
        func makeEventData(eventId: String, timestamp: Int64) throws -> Data {
            let object: [String: Any] = [
                "key": "foo",
                "name": "page_view",
                "url": "unknown",
                "tmpId": "tmp-id",
                "data": [String: String](),
                "eventId": eventId,
                "v": 1,
                "timestamp": timestamp
            ]
            return try JSONSerialization.data(withJSONObject: object)
        }

        let config = ReelevantAnalytics.Configuration(companyId: "foo", datasourceId: "bar")
        let sdk = ReelevantAnalytics.SDK(configuration: config)
        var seededQueue: [Data] = []
        for index in 0..<99 {
            seededQueue.append(try makeEventData(eventId: "event-\(index)", timestamp: Int64(11 + index)))
        }
        seededQueue.append(try makeEventData(eventId: "retried-old-event", timestamp: 1))
        UserDefaults.standard.set(seededQueue, forKey: "fail-queue")

        sdk.pushToFailQueue(data: try makeEventData(eventId: "new-event", timestamp: 200))

        let queue = UserDefaults.standard.array(forKey: "fail-queue") as? [Data]
        XCTAssertEqual(queue?.count, 100)
        let eventIds = try queue!.map { data in
            try JSONDecoder().decode(ReelevantAnalytics.BuiltEvent.self, from: data).eventId
        }
        XCTAssertFalse(eventIds.contains("retried-old-event"))
        XCTAssertTrue(eventIds.contains("event-0"))
        XCTAssertTrue(eventIds.contains("new-event"))
    }

    func testRetry() throws {
        // Init the SDK
        let config = ReelevantAnalytics.Configuration(companyId: "foo", datasourceId: "bar")
        config.endpoint = "http://localhost:9080/receive"
        config.retry = 1 // retry after 1s
        let sdk = ReelevantAnalytics.SDK(configuration: config)
        let event = ReelevantAnalytics.EventBuilder.page_view(labels: [:])
        
        // Create a local HTTP server to receive events
        let server = HttpServer()
        
        let exp = expectation(description: "Receiving a retried request")
        var receivedRequest: HttpRequest? = nil
        server["/receive"] = { request in
            let isFirstReq = receivedRequest == nil
            receivedRequest = request
            if isFirstReq {
                return .internalServerError(.none)
            }
            exp.fulfill()
            return .ok(.text("OK"))
        }
        try server.start(9080)
        
        // Send the page_view event
        sdk.send(event: event)
        
        // Wait for a request and then assert
        waitForExpectations(timeout: 3)
        
        let data = Data(receivedRequest!.body)
        let decoder = JSONDecoder()
        let receivedEvent = try decoder.decode(ReelevantAnalytics.BuiltEvent.self, from: data)
        XCTAssertEqual(receivedEvent.name, "page_view")
        
        server.stop()
    }

}
