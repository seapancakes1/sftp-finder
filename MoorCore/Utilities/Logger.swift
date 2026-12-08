import Foundation
import os

public enum MoorLog {
    public static let subsystem = "io.moor.Moor"

    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let fileProvider = Logger(subsystem: subsystem, category: "fileprovider")
    public static let sftp = Logger(subsystem: subsystem, category: "sftp")
    public static let ftp = Logger(subsystem: subsystem, category: "ftp")
    public static let keychain = Logger(subsystem: subsystem, category: "keychain")
    public static let plugin = Logger(subsystem: subsystem, category: "plugin")
    public static let minecraft = Logger(subsystem: subsystem, category: "minecraft")
}
