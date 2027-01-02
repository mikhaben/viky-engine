import AppKit
import VikyEngineAppleDesktop

_ = Paster(markerType: NSPasteboard.PasteboardType("com.example.consumer.pasteMarker"))
_ = Paster.pasteExisting
_ = DeliveryOrigin.current
_ = InputPermission.isAccessibilityTrusted
_ = KeychainSecretStore(service: "com.example.consumer", accessibleOnInsert: kSecAttrAccessibleWhenUnlocked as String)
