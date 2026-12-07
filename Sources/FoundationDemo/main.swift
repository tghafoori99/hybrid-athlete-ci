import Foundation
import TrainingCore

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-demo-\(UUID())")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let fixture = Fixture()
let watch = try ReplicaStore(path: dir.appendingPathComponent("watch.sqlite").path, role: .watch, fixture: fixture)
let phone = try ReplicaStore(path: dir.appendingPathComponent("phone.sqlite").path, role: .phone, fixture: fixture)
print("Synthetic workout — three offline confirmed sets")
for (id,reps) in zip(fixture.occurrenceIDs,[10,9,8]) {
    _ = try watch.record(occurrenceID:id,expectedRevision:0,action:.confirm,result:SetResult(weightGramsPerDumbbell:28000,repetitions:reps,rir:2))
}
print("Watch saved: \(try watch.getTrainingSummary().confirmedSets.count); phone before sync: \(try phone.getTrainingSummary().confirmedSets.count)")
for op in try watch.pendingOperations() {
    _ = try phone.ingest(op) // acknowledgement deliberately lost
    let retry = try phone.ingest(op)
    try watch.acknowledge(retry)
}
let before = try phone.getTrainingSummary()
print("Phone after repeated delivery: \(before.repetitions) reps, \(before.volumeKgReps) kg·reps, \(before.progression)")
let corrected = try watch.record(occurrenceID:fixture.occurrenceIDs[2],expectedRevision:1,action:.correct,result:SetResult(weightGramsPerDumbbell:28000,repetitions:7,rir:2))
try watch.acknowledge(phone.ingest(corrected))
let after = try phone.getTrainingSummary()
print("After correction: \(after.repetitions) reps, \(after.volumeKgReps) kg·reps; revision \(after.dataRevision)")
print("Pending watch operations: \(try watch.pendingOperations().count)")
let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
print("Read-only coach tool result (no AI service):")
print(String(decoding:try encoder.encode(after),as:UTF8.self))
