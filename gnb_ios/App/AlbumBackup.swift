import BackgroundTasks
import CryptoKit
import Foundation
import Network
import Photos
import SwiftUI

private func albumDigest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format:"%02x",$0) }.joined()
}

private enum AlbumError: Error { case disconnected, permission, changed, unavailable }

private struct Destination {
    let root: URL
    let node: String
    let cert: String
    var pin: String { albumDigest(root.lastPathComponent + "/" + node + "/" + cert) }
}

private final class AlbumClient: NSObject, URLSessionTaskDelegate {
    private lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    func close() { session.invalidateAndCancel() }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    private func call(_ op: String, _ body: [String:Any] = [:]) async throws -> Any {
        guard let url=URL(string:LocalApiClient.baseURL + "/api/v1/xfer/" + op) else { throw AlbumError.disconnected }
        var request=URLRequest(url:url,timeoutInterval:60)
        if op != "open" {
            request.httpMethod="POST"
            request.setValue("1",forHTTPHeaderField:"X-MyNet-Xfer")
            request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            request.httpBody=try JSONSerialization.data(withJSONObject:body)
        }
        let (data,response)=try await session.data(for:request)
        let code=(response as? HTTPURLResponse)?.statusCode
        if op=="open",code==303 {return true}
        guard code==200,let env=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let result=env["data"] else {throw AlbumError.disconnected}
        return result
    }
    func destination() async throws -> Destination {
        _ = try await call("open")
        guard let identity=try await call("identity") as? [String:Any],
              let id=identity["storage_id"] as? String,id.count==64,id.allSatisfy({$0.isHexDigit}) else {throw AlbumError.disconnected}
        let root=AppGroupPaths.homeURL.appendingPathComponent("var/xfer/"+id)
        let raw=try Data(contentsOf:root.appendingPathComponent("last-photo-target.json"))
        let target=try JSONDecoder().decode([String:String].self,from:raw)
        guard let node=target["node"],let cert=target["cert"],cert.count==64 else {throw AlbumError.unavailable}
        return Destination(root:root,node:node,cert:cert)
    }
    func send(_ dest:Destination, ids:[String]) async throws {
        guard let id=try await call("photo-send",["node":dest.node,"cert":dest.cert,"files":ids]) as? String else {throw AlbumError.disconnected}
        while true {
            try Task.checkCancellation()
            guard let status=try await call("photo-status",["id":id]) as? [String:Any] else {throw AlbumError.disconnected}
            switch status["state"] as? String {
            case "completed":
                guard (status["committed_assets"] as? Int ?? 0)+(status["skipped_already_committed"] as? Int ?? 0) == ids.count else {throw AlbumError.unavailable}
                return
            case "failed","cancelled","paused":throw AlbumError.disconnected
            default:try await Task.sleep(nanoseconds:750_000_000)
            }
        }
    }
}

@MainActor
final class AlbumBackup: ObservableObject {
    static let shared = AlbumBackup()
    static let taskID = "club.mynet.gnb.album"
    private let defaults=UserDefaults.standard
    private let key="mynet.backup.pin"
    private var work: Task<Bool,Never>?
    @Published private(set) var enabled=UserDefaults.standard.string(forKey:"mynet.backup.pin") != nil
    @Published var message=UserDefaults.standard.string(forKey:"mynet.backup.message") ?? "仅手动选择"
    @Published var candidate: String?
    private var pendingPin: String?
    private func status(_ text:String){message=text;defaults.set(text,forKey:"mynet.backup.message")}
    func register(){
        BGTaskScheduler.shared.register(forTaskWithIdentifier:Self.taskID,using:.main) { task in
            Task { @MainActor in
                let service=AlbumBackup.shared
                service.schedule()
                task.expirationHandler={ Task { @MainActor in service.work?.cancel() } }
                let result=await service.run()
                task.setTaskCompleted(success:result)
            }
        }
        schedule()
    }
    private func schedule(){
        guard enabled else{return}
        let req=BGProcessingTaskRequest(identifier:Self.taskID)
        req.requiresNetworkConnectivity=true
        req.requiresExternalPower=true
        req.earliestBeginDate=Date(timeIntervalSinceNow:15*60)
        do {try BGTaskScheduler.shared.submit(req)}
        catch {status("系统未安排后台任务，请检查后台刷新设置")}
    }
    func configure() async {
        if enabled {
            defaults.removeObject(forKey:key)
            enabled=false
            work?.cancel()
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:Self.taskID)
            status("已关闭 · 仅手动选择")
            return
        }
        let client=AlbumClient();defer{client.close()}
        do {
            let dest=try await client.destination()
            pendingPin=dest.pin
            candidate=dest.node
        } catch { status("请先连接组网并成功手动备份一张照片") }
    }
    func authorize() async {
        guard let pin=pendingPin else{return}
        pendingPin=nil
        guard await PHPhotoLibrary.requestAuthorization(for:.readWrite) == .authorized else {
            status("未授予完整访问，自动备份保持关闭");return
        }
        defaults.set(pin,forKey:key)
        enabled=true
        status("已开启 · 等待非计费网络")
        schedule()
        _=await run()
    }
    func run() async -> Bool {
        guard enabled,let pin=defaults.string(forKey:key) else{return false}
        if let work=work{return await work.value}
        let job=Task.detached(priority:.utility){ () -> Bool in
            do {
                let n=try await Self.scan(pin)
                await MainActor.run {if self.enabled {self.status("最近扫描完成 · 处理 "+String(n)+" 项")}}
                return true
            } catch {
                await MainActor.run {if self.enabled {self.status("等待重试 · 请检查授权、网络及接收设备")}}
                return false
            }
        }
        work=job
        let result=await job.value
        work=nil
        return result
    }
    private nonisolated static func scan(_ pin:String) async throws -> Int {
        let monitor=NWPathMonitor()
        monitor.start(queue:DispatchQueue(label:"club.mynet.album.path"))
        defer {monitor.cancel()}
        try await Task.sleep(nanoseconds:600_000_000)
        func check() throws {
            try Task.checkCancellation()
            let path=monitor.currentPath
            guard path.status == .satisfied,!path.isExpensive,!path.isConstrained,
                  UserDefaults.standard.string(forKey:"mynet.backup.pin")==pin,
                  PHPhotoLibrary.authorizationStatus(for:.readWrite) == .authorized else {throw AlbumError.permission}
        }
        try check()
        let client=AlbumClient();defer{client.close()}
        let dest=try await client.destination()
        guard dest.pin==pin else{throw AlbumError.changed}
        let options=PHFetchOptions()
        options.predicate=NSPredicate(format:"mediaType == %d OR mediaType == %d",PHAssetMediaType.image.rawValue,PHAssetMediaType.video.rawValue)
        options.includeHiddenAssets=false
        let assets=PHAsset.fetchAssets(with:options)
        let fm=FileManager.default
        let ledger=dest.root.appendingPathComponent("album-ledger/"+pin)
        try fm.createDirectory(at:ledger,withIntermediateDirectories:true)
        var count=0
        var deferred=false
        for index in 0..<assets.count {
            try check()
            let asset=assets.object(at:index)
            let stamp=albumDigest(asset.localIdentifier+"/"+String(asset.modificationDate?.timeIntervalSince1970 ?? 0))
            let marker=ledger.appendingPathComponent(stamp)
            if fm.fileExists(atPath:marker.path){continue}
            let resources=PHAssetResource.assetResources(for:asset).filter { [.photo,.video,.pairedVideo].contains($0.type) }
            if resources.isEmpty {continue}
            var ids=[String]()
            var submitted=false
            defer {
                if !submitted {for id in ids {try? fm.removeItem(at:dest.root.appendingPathComponent("out/"+id))}}
            }
            do {
                for resource in resources {
                    try check()
                    let id=albumDigest(UUID().uuidString)
                    let dir=dest.root.appendingPathComponent("out/"+id)
                    try fm.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
                    ids.append(id)
                    let name=(resource.originalFilename as NSString).lastPathComponent
                    guard !name.isEmpty,name != ".",name != ".." else{throw AlbumError.unavailable}
                    let opts=PHAssetResourceRequestOptions()
                    opts.isNetworkAccessAllowed=false
                    try await PHAssetResourceManager.default().writeData(for:resource,toFile:dir.appendingPathComponent(name),options:opts)
                }
            } catch {deferred=true;continue}
            try check()
            submitted=true
            try await client.send(dest,ids:ids)
            submitted=false
            try Data().write(to:marker,options:.atomic)
            count+=1
        }
        if deferred {throw AlbumError.unavailable}
        return count
    }
}

struct AlbumSettings: View {
    @ObservedObject private var backup=AlbumBackup.shared
    var body:some View {
        SettingsMenuRow(title:backup.enabled ? "关闭相册自动备份" : "开启相册自动备份",subtitle:backup.message) {
            Task {await backup.configure()}
        }
        .alert("自动备份全部本机照片和视频？",isPresented:Binding(get:{backup.candidate != nil},set:{if !$0 {backup.candidate=nil}})){
            Button("继续授权"){Task{await backup.authorize()}}
            Button("取消",role:.cancel){}
        } message:{
            Text("接收设备："+(backup.candidate ?? "")+"。仅使用非计费网络，首次扫描本机相册，之后增量备份。系统择机在充电时后台执行。不会删除原件或下载云端原片。")
        }
    }
}
