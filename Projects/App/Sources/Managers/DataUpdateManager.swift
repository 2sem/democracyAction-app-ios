//
//  DataUpdateManager.swift
//  democracyaction
//
//  Handles checking for and syncing Excel data updates
//  Called after app initialization to update data if bundled Excel is newer
//

import Foundation
import SwiftData

@MainActor
class DataUpdateManager: ObservableObject {
    @Published var progress: Double = 0.0
    @Published var status: UpdateStatus = .idle
    @Published var currentStep: String = ""

    enum UpdateStatus: Equatable {
        case idle
        case checking
        case updating
        case completed
        case failed(String)

        static func == (lhs: UpdateStatus, rhs: UpdateStatus) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle),
                 (.checking, .checking),
                 (.updating, .updating),
                 (.completed, .completed):
                return true
            case (.failed(let lhsMessage), .failed(let rhsMessage)):
                return lhsMessage == rhsMessage
            default:
                return false
            }
        }
    }

    /// Check if bundled Excel has updates and sync if needed
    /// - Returns: true if data was updated, false if no update needed
    func checkAndUpdateIfNeeded(modelContext: ModelContext) async -> Bool {
        print("[DataUpdate] checkAndUpdateIfNeeded started")

        status = .checking
        currentStep = "데이터 업데이트 확인 중..."

        // Load bundled Excel to check version
        guard let excelURL = Bundle.main.url(
            forResource: "direct_democracy",
            withExtension: "xlsx",
            subdirectory: "Resources/Datas"
        ) ?? Bundle.main.url(
            forResource: "direct_democracy",
            withExtension: "xlsx"
        ) else {
            print("[DataUpdate] Bundled Excel not found")
            status = .completed
            currentStep = "업데이트 가능 없음"
            return false
        }

        let excel = DAExcelController(excelURL)
        let bundledVersion = excel.version
        let currentVersion = DADefaults.DataVersion

        print("[DataUpdate] Bundled version: \(bundledVersion), Current version: \(currentVersion)")

        // Check if update is needed
        guard bundledVersion > currentVersion else {
            print("[DataUpdate] Data is up to date")
            status = .completed
            currentStep = "데이터가 최신 상태임"
            return false
        }

        // Update needed
        print("[DataUpdate] Update available: \(currentVersion) → \(bundledVersion)")
        status = .updating
        currentStep = "데이터 업데이트 중..."

        do {
            try await syncUpdates(excel: excel, modelContext: modelContext)
            print("[DataUpdate] Update completed successfully")
            status = .completed
            currentStep = "업데이트 완료"
            return true
        } catch {
            print("[DataUpdate] Update failed: \(error.localizedDescription)")
            status = .failed(error.localizedDescription)
            currentStep = "업데이트 실패: \(error.localizedDescription)"
            return false
        }
    }

    /// Sync updates from Excel to SwiftData
    private func syncUpdates(excel: DAExcelController, modelContext: ModelContext) async throws {
        print("[DataUpdate] Syncing updates from Excel version \(excel.version)")

        // Load Excel data
        excel.loadFromFlie()

        // Progress tracking
        currentStep = "그룹 동기화 중..."
        progress = 0.0

        // Sync groups (update existing, add new)
        try await syncGroupUpdates(excel: excel, modelContext: modelContext)
        progress = 0.25

        // Sync persons (update existing, add new, remove deleted)
        currentStep = "정치인 동기화 중..."
        try await syncPersonUpdates(excel: excel, modelContext: modelContext)
        progress = 0.75

        // Sync events
        currentStep = "이벤트 동기화 중..."
        try await syncEventUpdates(excel: excel, modelContext: modelContext)
        progress = 0.95

        // Final save
        currentStep = "업데이트 저장 중..."
        try modelContext.save()

        // Update version and date
        DADefaults.DataVersion = excel.version
        DADefaults.DataUpdateDate = excel.updateDate
        progress = 1.0

        print("[DataUpdate] Sync completed - updated to version \(excel.version), date: \(excel.updateDate)")
    }

    // MARK: - Update Sync Methods

    /// Sync group updates from Excel
    private func syncGroupUpdates(excel: DAExcelController, modelContext: ModelContext) async throws {
        let excelGroups = Array(excel.groups.values)
        print("[DataUpdate] Syncing \(excelGroups.count) groups")

        // Get existing groups
        let existingGroups = try modelContext.fetch(FetchDescriptor<Group>())
        let groupsByNo = Dictionary(uniqueKeysWithValues: existingGroups.map { ($0.no, $0) })

        for excelGroup in excelGroups {
            let groupNo = Int16(excelGroup.id)
            let targetGroup: Group

            if let existingGroup = groupsByNo[groupNo] {
                existingGroup.name = excelGroup.title
                existingGroup.detail = excelGroup.detail
                targetGroup = existingGroup
                print("[DataUpdate] Updated group \(groupNo): \(excelGroup.title)")
            } else {
                let newGroup = Group(no: groupNo, name: excelGroup.title)
                newGroup.detail = excelGroup.detail
                modelContext.insert(newGroup)
                targetGroup = newGroup
                print("[DataUpdate] Added new group \(groupNo): \(excelGroup.title)")
            }

            replaceContacts(for: targetGroup, from: excelGroup, modelContext: modelContext)
        }

        try modelContext.save()
    }

    /// Sync person updates from Excel
    private func syncPersonUpdates(excel: DAExcelController, modelContext: ModelContext) async throws {
        let excelPersons = excel.persons
        print("[DataUpdate] Syncing \(excelPersons.count) persons")

        // Get existing persons and groups
        let existingPersons = try modelContext.fetch(FetchDescriptor<Person>())
        let personsByNo = Dictionary(uniqueKeysWithValues: existingPersons.map { ($0.no, $0) })

        let existingGroups = try modelContext.fetch(FetchDescriptor<Group>())
        let groupsByNo = Dictionary(uniqueKeysWithValues: existingGroups.map { ($0.no, $0) })

        // Track which persons exist in Excel
        var excelPersonNos = Set<Int16>()

        for excelPerson in excelPersons {
            let personNo = Int16(excelPerson.id)
            excelPersonNos.insert(personNo)
            let targetPerson: Person

            if let existingPerson = personsByNo[personNo] {
                existingPerson.name = excelPerson.name
                existingPerson.nameCharacters = excelPerson.name.getKoreanParts(false) ?? ""
                existingPerson.nameFirstCharacter = String(excelPerson.name.first ?? Character(""))
                existingPerson.nameFirstCharacters = excelPerson.name.getKoreanChoSeongs(false) ?? "?"

                existingPerson.area = excelPerson.area.isEmpty ? nil : excelPerson.area
                if let area = existingPerson.area {
                    existingPerson.areaCharacters = area
                    existingPerson.areaFirstCharacter = String(area.first ?? Character(""))
                    existingPerson.areaFirstCharacters = area.getKoreanChoSeongs(false)
                } else {
                    existingPerson.areaCharacters = nil
                    existingPerson.areaFirstCharacter = nil
                    existingPerson.areaFirstCharacters = nil
                }

                existingPerson.email = excelPerson.email.isEmpty ? nil : excelPerson.email
                existingPerson.job = excelPerson.title.isEmpty ? nil : excelPerson.title
                existingPerson.group = groupsByNo[Int16(excelPerson.groupId)]
                targetPerson = existingPerson

                print("[DataUpdate] Updated person \(personNo): \(excelPerson.name)")
            } else {
                let newPerson = Person(
                    no: personNo,
                    name: excelPerson.name,
                    nameCharacters: excelPerson.name,
                    nameFirstCharacter: String(excelPerson.name.first ?? Character("")),
                    nameFirstCharacters: excelPerson.name.getKoreanChoSeongs(false) ?? "?"
                )

                newPerson.area = excelPerson.area.isEmpty ? nil : excelPerson.area
                if let area = newPerson.area {
                    newPerson.areaCharacters = area
                    newPerson.areaFirstCharacter = String(area.first ?? Character(""))
                    newPerson.areaFirstCharacters = area.getKoreanChoSeongs(false)
                }

                newPerson.email = excelPerson.email.isEmpty ? nil : excelPerson.email
                newPerson.job = excelPerson.title.isEmpty ? nil : excelPerson.title
                newPerson.group = groupsByNo[Int16(excelPerson.groupId)]

                modelContext.insert(newPerson)
                targetPerson = newPerson
                print("[DataUpdate] Added new person \(personNo): \(excelPerson.name)")
            }

            replaceContacts(for: targetPerson, from: excelPerson, modelContext: modelContext)
        }

        // Remove persons that no longer exist in Excel
        for existingPerson in existingPersons {
            if !excelPersonNos.contains(existingPerson.no) {
                print("[DataUpdate] Removing deleted person \(existingPerson.no): \(existingPerson.name)")
                modelContext.delete(existingPerson)
            }
        }

        try modelContext.save()
    }

    private func replaceContacts(for group: Group, from excelGroup: DAExcelGroupInfo, modelContext: ModelContext) {
        for phone in group.phones ?? [] {
            modelContext.delete(phone)
        }
        group.phones = []

        for message in group.messages ?? [] {
            modelContext.delete(message)
        }
        group.messages = []

        for web in group.webs ?? [] {
            modelContext.delete(web)
        }
        group.webs = []

        for excelPhone in excelGroup.phones {
            let phone = Phone(
                name: excelPhone.name,
                number: excelPhone.number,
                sms: excelPhone.name == "휴대폰"
            )
            phone.group = group
            modelContext.insert(phone)
        }

        for (name, account) in buildMessageTools(
            twitter: excelGroup.twitter,
            facebook: excelGroup.facebook,
            kakao: excelGroup.kakao,
            instagram: excelGroup.instagram
        ) {
            let message = MessageTool(name: name, account: account)
            message.group = group
            modelContext.insert(message)
        }

        for (name, url) in buildWebs(
            homepage: excelGroup.web,
            blog: excelGroup.blog,
            youtube: excelGroup.youtube,
            cafe: excelGroup.cafe,
            cyworld: excelGroup.cyworld
        ) {
            let web = Web(name: name, url: url)
            web.group = group
            modelContext.insert(web)
        }
    }

    private func replaceContacts(for person: Person, from excelPerson: DAExcelPersonInfo, modelContext: ModelContext) {
        for phone in person.phones ?? [] {
            modelContext.delete(phone)
        }
        person.phones = []

        for message in person.messages ?? [] {
            modelContext.delete(message)
        }
        person.messages = []

        for web in person.webs ?? [] {
            modelContext.delete(web)
        }
        person.webs = []

        for excelPhone in excelPerson.phones {
            let phone = Phone(
                name: excelPhone.name,
                number: excelPhone.number,
                sms: excelPhone.name == "휴대폰"
            )
            phone.person = person
            modelContext.insert(phone)
        }

        for (name, account) in buildMessageTools(
            twitter: excelPerson.twitter,
            facebook: excelPerson.facebook,
            kakao: excelPerson.kakao,
            instagram: excelPerson.instagram
        ) {
            let message = MessageTool(name: name, account: account)
            message.person = person
            modelContext.insert(message)
        }

        for (name, url) in buildWebs(
            homepage: excelPerson.web,
            blog: excelPerson.blog,
            youtube: excelPerson.youtube,
            cafe: excelPerson.cafe,
            cyworld: excelPerson.cyworld
        ) {
            let web = Web(name: name, url: url)
            web.person = person
            modelContext.insert(web)
        }
    }

    private func buildMessageTools(
        twitter: String,
        facebook: String,
        kakao: String,
        instagram: String
    ) -> [(name: String, account: String)] {
        var tools: [(String, String)] = []
        if !twitter.isEmpty { tools.append((MessageTool.EntityNames.twitter, twitter)) }
        if !facebook.isEmpty { tools.append((MessageTool.EntityNames.facebook, facebook)) }
        if !kakao.isEmpty { tools.append((MessageTool.EntityNames.kakao, kakao)) }
        if !instagram.isEmpty { tools.append((MessageTool.EntityNames.instagram, instagram)) }
        return tools
    }

    private func buildWebs(
        homepage: String,
        blog: String,
        youtube: String,
        cafe: String,
        cyworld: String
    ) -> [(name: String, url: String)] {
        var webs: [(String, String)] = []
        if !homepage.isEmpty { webs.append((Web.EntityNames.homepage, homepage)) }
        if !blog.isEmpty { webs.append((Web.EntityNames.blog, blog)) }
        if !youtube.isEmpty { webs.append((Web.EntityNames.youtube, youtube)) }
        if !cafe.isEmpty { webs.append((Web.EntityNames.cafe, cafe)) }
        if !cyworld.isEmpty { webs.append((Web.EntityNames.cyworld, cyworld)) }
        return webs
    }

    /// Sync event updates from Excel
    private func syncEventUpdates(excel: DAExcelController, modelContext: ModelContext) async throws {
        let excelEventGroups = excel.eventGroups
        print("[DataUpdate] Syncing \(excelEventGroups.count) event groups")

        // Get existing event groups
        let existingEventGroups = try modelContext.fetch(FetchDescriptor<EventGroup>())
        let eventGroupsByNo = Dictionary(uniqueKeysWithValues: existingEventGroups.map { ($0.no, $0) })

        for excelEventGroup in excelEventGroups {
            let eventGroupNo = Int16(excelEventGroup.no)

            if let existingEventGroup = eventGroupsByNo[eventGroupNo] {
                // Update existing event group
                existingEventGroup.name = excelEventGroup.name
                existingEventGroup.detail = excelEventGroup.detail
            } else {
                // Add new event group
                let newEventGroup = EventGroup(no: eventGroupNo, name: excelEventGroup.name)
                newEventGroup.detail = excelEventGroup.detail
                modelContext.insert(newEventGroup)
            }
        }

        try modelContext.save()
    }
}
