import Foundation
import XCTest
@testable import TrainingCore

final class FoundationTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-test-\(UUID())")
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    }
    override func tearDownWithError() throws { if let dir { try FileManager.default.removeItem(at:dir) } }
    private func store(_ role:ReplicaRole,_ f:Fixture) throws -> ReplicaStore {
        try ReplicaStore(path:dir.appendingPathComponent("\(role.rawValue).sqlite").path,role:role,fixture:f)
    }
    private func result(_ reps:Int=8,_ rir:Int?=2,_ weight:Int=28000) -> SetResult {
        SetResult(weightGramsPerDumbbell:weight,repetitions:reps,rir:rir)
    }
    private func confirm(_ w:ReplicaStore,_ i:Int=0,_ reps:Int=8) throws -> SyncOperation {
        try w.record(occurrenceID:w.fixture.occurrenceIDs[i],expectedRevision:0,action:.confirm,result:result(reps))
    }
    func testSuggestionsDoNotBecomeSets() throws {
        let f=Fixture(); let w=try store(.watch,f)
        let s=try w.getTrainingSummary()
        XCTAssertEqual(s.plannedSetCount,3); XCTAssertEqual(s.confirmedSets.count,0); XCTAssertEqual(s.volumeGramReps,0)
        XCTAssertNil(try w.restDeadlineMilliseconds()); XCTAssertTrue(try w.pendingOperations().isEmpty)
    }
    func testOfflineReopenAndTimerPersistence() throws {
        let f=Fixture(); var w:ReplicaStore?=try store(.watch,f)
        let now=Date(timeIntervalSince1970:1000)
        let op=try w!.record(occurrenceID:f.occurrenceIDs[0],expectedRevision:0,action:.confirm,result:result(),now:now)
        w=nil; let reopened=try store(.watch,f)
        XCTAssertEqual(try reopened.pendingOperations(),[op]); XCTAssertEqual(try reopened.getTrainingSummary().volumeKgReps,448)
        XCTAssertEqual(try reopened.restDeadlineMilliseconds(),1_120_000)
    }
    func testLocalTransactionRollbackIncludingRestAndOutbox() throws {
        let f=Fixture(); let w=try store(.watch,f); let id=UUID()
        XCTAssertThrowsError(try w.record(occurrenceID:f.occurrenceIDs[0],expectedRevision:0,action:.confirm,result:result(),operationID:id,injectFailure:true))
        XCTAssertTrue(try w.pendingOperations().isEmpty); XCTAssertEqual(try w.getTrainingSummary().dataRevision,0)
        XCTAssertEqual(try w.getTrainingSummary().confirmedSets.count,0); XCTAssertNil(try w.restDeadlineMilliseconds())
        let op=try w.record(occurrenceID:f.occurrenceIDs[0],expectedRevision:0,action:.confirm,result:result(),operationID:id)
        XCTAssertEqual(op.sequence,1)
    }
    func testLocalIdempotentRetryAndCompetingConfirmation() throws {
        let f=Fixture(); let w=try store(.watch,f); let id=UUID()
        let a=try w.record(occurrenceID:f.occurrenceIDs[0],expectedRevision:0,action:.confirm,result:result(),operationID:id)
        let b=try w.record(occurrenceID:f.occurrenceIDs[0],expectedRevision:0,action:.confirm,result:result(),operationID:id)
        XCTAssertEqual(a,b); XCTAssertEqual(try w.pendingOperations().count,1)
        XCTAssertThrowsError(try confirm(w)); XCTAssertThrowsError(try w.record(occurrenceID:f.occurrenceIDs[0],expectedRevision:0,action:.confirm,result:result(9),operationID:id))
    }
    func testPhoneCommitLostAckAndReplayAfterReopen() throws {
        let f=Fixture(); let w=try store(.watch,f); var p:ReplicaStore?=try store(.phone,f)
        let op=try confirm(w); let first=try p!.ingest(op); p=nil
        XCTAssertEqual(try w.pendingOperations().count,1)
        let reopened=try store(.phone,f); let second=try reopened.ingest(op)
        XCTAssertEqual(first,second); XCTAssertEqual(second.disposition,.applied)
        try w.acknowledge(second); XCTAssertTrue(try w.pendingOperations().isEmpty)
        XCTAssertEqual(try reopened.getTrainingSummary().confirmedSets.count,1); XCTAssertEqual(try reopened.getTrainingSummary().dataRevision,1)
    }
    func testReceiverFailureRollsBackRecordAndReceipt() throws {
        let f=Fixture(); let w=try store(.watch,f); let p=try store(.phone,f); let op=try confirm(w)
        XCTAssertThrowsError(try p.ingest(op,injectFailure:true)); XCTAssertEqual(try p.getTrainingSummary().confirmedSets.count,0)
        XCTAssertEqual(try p.getTrainingSummary().dataRevision,0); XCTAssertEqual(try w.pendingOperations().count,1)
        try w.acknowledge(p.ingest(op)); XCTAssertEqual(try p.getTrainingSummary().confirmedSets.count,1)
    }
    func testVolumeCorrectionAndVoidNoStaleMetrics() throws {
        let f=Fixture(); let w=try store(.watch,f); let p=try store(.phone,f)
        for (i,reps) in [10,9,8].enumerated() { try w.acknowledge(p.ingest(confirm(w,i,reps))) }
        let before=try p.getTrainingSummary(); XCTAssertEqual(before.volumeGramReps,1_512_000); XCTAssertEqual(before.repetitions,27); XCTAssertEqual(before.progression,"REP_RANGE_TOP_NOT_MET")
        let correction=try w.record(occurrenceID:f.occurrenceIDs[2],expectedRevision:1,action:.correct,result:result(7))
        try w.acknowledge(p.ingest(correction)); let after=try p.getTrainingSummary(); XCTAssertEqual(after.volumeGramReps,1_456_000); XCTAssertEqual(after.repetitions,26); XCTAssertEqual(after.dataRevision,4)
        let void=try w.record(occurrenceID:f.occurrenceIDs[2],expectedRevision:2,action:.void,result:nil)
        try w.acknowledge(p.ingest(void)); let final=try p.getTrainingSummary(); XCTAssertEqual(final.volumeGramReps,1_064_000); XCTAssertEqual(final.progression,"INCOMPLETE_SESSION"); XCTAssertEqual(final.dataRevision,5)
        XCTAssertNil(try w.restDeadlineMilliseconds()); XCTAssertEqual(try w.getTrainingSummary(),final)
    }
    func testOutOfOrderCorrectionDeferredAndRetried() throws {
        let f=Fixture(); let w=try store(.watch,f); var p:ReplicaStore?=try store(.phone,f)
        let first=try confirm(w); let second=try w.record(occurrenceID:f.occurrenceIDs[0],expectedRevision:1,action:.correct,result:result(7))
        let receipt=try p!.ingest(second); XCTAssertEqual(receipt.disposition,.deferred); try w.acknowledge(receipt)
        XCTAssertEqual(try w.pendingOperations().count,2); XCTAssertEqual(try p!.getTrainingSummary().confirmedSets.count,0)
        p=nil; let reopened=try store(.phone,f)
        try w.acknowledge(reopened.ingest(first)); try w.acknowledge(reopened.ingest(second))
        XCTAssertEqual(try reopened.getTrainingSummary().repetitions,7); XCTAssertEqual(try reopened.getTrainingSummary().dataRevision,2)
        try w.acknowledge(receipt) // delayed deferred receipt must not reopen terminal outbox
        XCTAssertTrue(try w.pendingOperations().isEmpty)
    }
    func testDifferentOperationSameOccurrenceConflicts() throws {
        let f=Fixture(); let w=try store(.watch,f); let p=try store(.phone,f); let a=try confirm(w)
        _=try p.ingest(a)
        let b=SyncOperation(deviceID:f.writerID,sequence:2,workoutID:f.workoutID,occurrenceID:a.occurrenceID,expectedRevision:0,action:.confirm,result:result(9))
        let receipt=try p.ingest(b); XCTAssertEqual(receipt.disposition,.conflict); XCTAssertEqual(try p.ingest(b),receipt)
        XCTAssertEqual(try p.getTrainingSummary().repetitions,8); XCTAssertEqual(try p.getTrainingSummary().dataRevision,1)
    }
    func testSameOperationIDAlteredPayloadRejected() throws {
        let f=Fixture(); let w=try store(.watch,f); let p=try store(.phone,f); let a=try confirm(w)
        _=try p.ingest(a)
        let b=SyncOperation(operationID:a.operationID,deviceID:a.deviceID,sequence:a.sequence,workoutID:a.workoutID,occurrenceID:a.occurrenceID,expectedRevision:0,action:.confirm,result:result(9))
        XCTAssertThrowsError(try p.ingest(b)); XCTAssertEqual(try p.getTrainingSummary().repetitions,8)
    }
    func testDeviceSequenceCollisionRejected() throws {
        let f=Fixture(); let w=try store(.watch,f); let p=try store(.phone,f); let a=try confirm(w)
        _=try p.ingest(a)
        let b=SyncOperation(deviceID:a.deviceID,sequence:a.sequence,workoutID:a.workoutID,occurrenceID:f.occurrenceIDs[1],expectedRevision:0,action:.confirm,result:result())
        XCTAssertThrowsError(try p.ingest(b)); XCTAssertEqual(try p.getTrainingSummary().confirmedSets.count,1)
    }
    func testVoidPreventsSilentResurrection() throws {
        let f=Fixture(); let w=try store(.watch,f); let p=try store(.phone,f)
        let a=try confirm(w); try w.acknowledge(p.ingest(a))
        let b=try w.record(occurrenceID:a.occurrenceID,expectedRevision:1,action:.void,result:nil); try w.acknowledge(p.ingest(b))
        let c=SyncOperation(deviceID:a.deviceID,sequence:3,workoutID:a.workoutID,occurrenceID:a.occurrenceID,expectedRevision:2,action:.correct,result:result(9))
        XCTAssertEqual(try p.ingest(c).disposition,.conflict); XCTAssertEqual(try p.getTrainingSummary().confirmedSets.count,0)
    }
    func testInvalidInputAndUnknownOccurrenceAndPhoneWritesRejected() throws {
        let f=Fixture(); let w=try store(.watch,f); let p=try store(.phone,f)
        XCTAssertThrowsError(try w.record(occurrenceID:f.occurrenceIDs[0],expectedRevision:0,action:.confirm,result:result(0)))
        XCTAssertThrowsError(try w.record(occurrenceID:UUID(),expectedRevision:0,action:.confirm,result:result()))
        XCTAssertThrowsError(try confirm(p)); XCTAssertEqual(try w.getTrainingSummary().dataRevision,0)
        let bad=SyncOperation(deviceID:UUID(),sequence:1,workoutID:f.workoutID,occurrenceID:f.occurrenceIDs[0],expectedRevision:0,action:.confirm,result:result())
        XCTAssertEqual(try p.ingest(bad).disposition,.conflict); XCTAssertEqual(try p.getTrainingSummary().dataRevision,0)
    }
    func testReceiptMustMatchPayload() throws {
        let f=Fixture(); let w=try store(.watch,f); let p=try store(.phone,f); let a=try confirm(w)
        let b=SyncOperation(operationID:a.operationID,deviceID:a.deviceID,sequence:a.sequence,workoutID:a.workoutID,occurrenceID:a.occurrenceID,expectedRevision:0,action:.confirm,result:result(9))
        let wrong=try p.ingest(b)
        XCTAssertThrowsError(try w.acknowledge(wrong)); XCTAssertEqual(try w.pendingOperations(),[a])
    }
    func testConflictingReceiptBlocksInsteadOfDisappearing() throws {
        let f=Fixture(); let w=try store(.watch,f); let p=try store(.phone,f); let a=try confirm(w)
        let b=SyncOperation(deviceID:a.deviceID,sequence:100,workoutID:a.workoutID,occurrenceID:a.occurrenceID,expectedRevision:0,action:.confirm,result:result(9))
        _=try p.ingest(b); try w.acknowledge(p.ingest(a)); XCTAssertTrue(try w.pendingOperations().isEmpty); XCTAssertEqual(try w.blockedOperations(),[a])
    }
    func testHundredOfflineSetsAndReverseDeliveryPlusDuplicates() throws {
        let f=Fixture(setCount:100); var w:ReplicaStore?=try store(.watch,f); let p=try store(.phone,f)
        for i in 0..<100 { _=try confirm(w!,i,8) }
        w=nil; let reopened=try store(.watch,f); let queued=try reopened.pendingOperations()
        XCTAssertEqual(queued.count,100)
        for op in queued.reversed() { _=try p.ingest(op); try reopened.acknowledge(p.ingest(op)) }
        XCTAssertEqual(try p.getTrainingSummary().confirmedSets.count,100); XCTAssertEqual(try p.getTrainingSummary().volumeGramReps,44_800_000)
        XCTAssertEqual(try p.getTrainingSummary(),try reopened.getTrainingSummary()); XCTAssertTrue(try reopened.pendingOperations().isEmpty)
    }
    func testProgressionRequiresEffortAndNoAutomaticLoadIncrease() throws {
        let f=Fixture(); let w=try store(.watch,f)
        for i in 0..<3 { _=try w.record(occurrenceID:f.occurrenceIDs[i],expectedRevision:0,action:.confirm,result:result(10,i==2 ? nil : 2)) }
        XCTAssertEqual(try w.getTrainingSummary().progression,"CHECK_EFFORT_BEFORE_PROGRESSION")
        _=try w.record(occurrenceID:f.occurrenceIDs[2],expectedRevision:1,action:.correct,result:result(10,2))
        XCTAssertEqual(try w.getTrainingSummary().progression,"REVIEW_CANDIDATE_INCREASE")
        _=try w.record(occurrenceID:f.occurrenceIDs[2],expectedRevision:2,action:.correct,result:result(10,0))
        XCTAssertEqual(try w.getTrainingSummary().progression,"HOLD_REVIEW_EFFORT")
    }
    func testCalculationReferenceAndMissingData() throws {
        XCTAssertEqual(try Calculations.sessionRPE(minutes:75,rpe:7),525)
        XCTAssertNil(try Calculations.sessionRPE(minutes:75,rpe:nil))
        XCTAssertEqual(try Calculations.paceSecondsPerKm(seconds:1800,metres:4000),450,accuracy:1e-10)
        XCTAssertThrowsError(try Calculations.paceSecondsPerKm(seconds:1800,metres:0)); XCTAssertThrowsError(try Calculations.sessionRPE(minutes:.nan,rpe:4))
        XCTAssertThrowsError(try Calculations.sessionRPE(minutes:75,rpe:11))
    }
    func testReopenRejectsDifferentFixtureOrRole() throws {
        let f=Fixture(); _=try store(.watch,f)
        XCTAssertThrowsError(try store(.watch,Fixture()))
        XCTAssertThrowsError(try ReplicaStore(path:dir.appendingPathComponent("watch.sqlite").path,role:.phone,fixture:f))
    }
}
