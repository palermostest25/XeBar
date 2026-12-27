// Calls the helper directly, without the app's own checks, to show that the helper decides who may talk to it.
import Foundation

@objc protocol Helper {
    func handle(_ request: Data, authorization: Data, reply: @escaping (Data) -> Void)
}

let connection = NSXPCConnection(machServiceName: "io.github.palermostest25.XeBar.Helper", options: .privileged)
connection.remoteObjectInterface = NSXPCInterface(with: Helper.self)
connection.resume()
let proxy = connection.remoteObjectProxyWithErrorHandler { print("refused: \($0.localizedDescription)"); exit(3) } as! Helper
proxy.handle(Data(CommandLine.arguments[1].utf8), authorization: Data()) { print("answered: \(String(decoding: $0.prefix(200), as: UTF8.self))"); exit(0) }
DispatchQueue.main.asyncAfter(deadline: .now() + 120) { print("no answer"); exit(4) }
dispatchMain()
