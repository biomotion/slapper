// SettingsDerived.swift — values derived from several settings fields (phase C additions to the contract).
import Foundation

extension SlapperSettings {
    /// The pack USB Moaner plays (its mode pack for `.packDefault` slots and rules): Slap Mode's pack while
    /// usb.followSlapPack is on (SlapMac: "same voice packs but no slapping required"), else usb.packID.
    public var usbModePackID: String { usb.followSlapPack ? slap.packID : usb.packID }
}
