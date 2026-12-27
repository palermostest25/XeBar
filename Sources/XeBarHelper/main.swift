import Foundation
import XeBarCore
import XeBarSystem

// Started on demand by launchd. Without a Developer ID signature callers cannot be authenticated, so it refuses to run.
guard geteuid() == 0 else { FileHandle.standardError.write(Data("XeBarHelper must be started by launchd.\n".utf8)); exit(77) }
guard let team = CodeIdentity.team(), let requirement = XeBarIdentity.requirement(identifier: XeBarIdentity.appID, team: team) else {
    FileHandle.standardError.write(Data("XeBarHelper refuses to run without a Developer ID signature.\n".utf8))
    exit(78)
}
umask(0o022)
AdminAuthorization.defineRight()
let service = HelperService.live()
let listener = NSXPCListener(machServiceName: XeBarIdentity.helperID)
listener.setConnectionCodeSigningRequirement(requirement)
listener.delegate = service
listener.resume()
// Give the privileges back when nothing needs them. launchd starts the helper again on the next request.
let timer = DispatchSource.makeTimerSource(queue: .main)
timer.schedule(deadline: .now() + 60, repeating: 30)
timer.setEventHandler { if service.isIdle { exit(0) } }
timer.resume()
dispatchMain()
