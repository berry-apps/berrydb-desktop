import BerryDriverKit
import Foundation

/// Not `Bundle.module` first, which ends a packaged app (`resourceBundle(named:)`).
let berryModuleBundle: Bundle = resourceBundle(named: "BerryDB_BerryUI.bundle") ?? .module

/// Localized string lookup for BerryUI: the app follows the SYSTEM
/// language. English is the base; Vietnamese lives in `Resources/vi.lproj`.
/// Interpolations map to format keys automatically
/// (e.g. `L("Tables (\(n))")` looks up "Tables (%lld)").
///
/// Public so the App target's menu commands (which live outside BerryUI, where
/// the scenes are declared) resolve against the same `.lproj` catalog.
public func L(_ key: String.LocalizationValue) -> String {
    String(localized: key, bundle: berryModuleBundle)
}
