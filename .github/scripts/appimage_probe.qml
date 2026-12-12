// Run-time check of a packaged desktop build, loaded with
// "--loadQml appimage_probe.qml" (QT_QPA_PLATFORM=offscreen works without a
// display). It prints PROBE lines that the workflow checks: the map service
// of the log viewer (geoservices plugins) and QtQuick.LocalStorage (SQLite).
import QtQuick
import QtLocation
import QtQuick.LocalStorage

Item {
    Plugin { id: osm; name: "osm" }

    Component.onCompleted: {
        console.log("PROBE geoservices=" + osm.availableServiceProviders.join(","))
        try {
            var db = LocalStorage.openDatabaseSync("vt_probe", "1.0", "probe", 1000)
            db.transaction(function(tx) { tx.executeSql("CREATE TABLE IF NOT EXISTS t(x)") })
            console.log("PROBE localstorage=ok")
        } catch (e) {
            console.log("PROBE localstorage=" + e)
        }
        console.log("PROBE done")
    }
}
