import Foundation

/// The resource bundle `name`, such as "BerryDB_BerryUI.bundle", of the
/// packaged app or beside a program that runs from the build directory.
///
/// A module asks here before its own `Bundle.module`, which SwiftPM generates
/// and which ends the process when it does not find the bundle. That accessor
/// looks in the folder of the app itself, where code signing allows nothing
/// beside `Contents`, and at the path of the build directory, which exists
/// only on the Mac that built the app. `scripts/make_app.sh` copies the
/// bundles into `Contents/Resources`. What is left for `Bundle.module` is a
/// test, whose runner has them in neither place.
public func resourceBundle(named name: String) -> Bundle? { resourceBundle(named: name, of: .main) }

func resourceBundle(named name: String, of program: Bundle) -> Bundle? {
    for folder in [program.resourceURL, program.bundleURL] {
        if let folder, let bundle = Bundle(url: folder.appendingPathComponent(name)) { return bundle }
    }
    return nil
}
