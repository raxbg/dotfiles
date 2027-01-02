pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Shapes

Item {
    id: avatar

    required property var agent
    required property real phase
    readonly property bool working: agent?.state === "running"
    readonly property int variantIndex: (agent?.number ?? 1) - 1
    readonly property bool cloud: variantIndex % 2 === 1
    readonly property list<color> colors: ["#79d7ff", "#ffae85", "#c4a4ff", "#72e0a9", "#f7d475", "#f69cce", "#6ae4dd", "#ffa6ab", "#acbaff"]
    readonly property color tint: colors[variantIndex % colors.length]
    readonly property real angle: phase + variantIndex * 0.83

    Item {
        anchors.centerIn: parent
        width: 24
        height: 24
        scale: Math.min(avatar.width, avatar.height) / width

        Shape {
            anchors.fill: parent
            visible: !avatar.cloud
            rotation: Math.sin(avatar.angle * (avatar.working ? 7 : 1)) * (avatar.working ? 22 : 6)
            transform: Scale {
                origin.x: 12
                origin.y: 12
                xScale: 1 + Math.sin(avatar.angle * (avatar.working ? 8 : 2)) * (avatar.working ? 0.17 : 0.05)
                yScale: 1 - (xScale - 1) * 0.7
            }

            ShapePath {
                fillColor: avatar.tint
                strokeColor: "transparent"
                PathSvg { path: "M 3,12 C 2,7 6,3 11,4 C 15,2 20,5 20,10 C 23,14 19,19 15,20 C 9,23 3,19 3,12 Z" }
            }
            ShapePath {
                fillColor: "#50ffffff"
                strokeColor: "transparent"
                PathSvg { path: "M 6,10 C 6,7 10,5 13,6 C 10,7 8,8 6,10 Z" }
            }
            ShapePath {
                fillColor: "transparent"
                strokeColor: "#242e42"
                strokeWidth: 1.6
                capStyle: ShapePath.RoundCap
                PathSvg { path: "M 9.5,10.5 v 3 M 14.5,10.5 v 3" }
            }
        }

        Item {
            id: pointCloud
            anchors.fill: parent
            visible: avatar.cloud

            readonly property int dotCount: 28
            readonly property real goldenAngle: Math.PI * (3 - Math.sqrt(5))
            readonly property real sweep: avatar.working && avatar.cloud ? avatar.angle * 4 / (2 * Math.PI) : 0
            readonly property real direction: Math.floor(sweep) % 4 * goldenAngle
            readonly property real directionX: Math.cos(direction)
            readonly property real directionY: Math.sin(direction)
            // Start and end outside the cloud so changing direction doesn't flash.
            readonly property real waveCenter: (sweep % 1 - 0.5) * 28

            Repeater {
                model: avatar.cloud ? pointCloud.dotCount : 0
                delegate: Rectangle {
                    required property int index
                    readonly property real radiusFraction: Math.sqrt((index + 0.5) / pointCloud.dotCount)
                    readonly property real azimuth: index * pointCloud.goldenAngle
                    readonly property real baseX: 8.6 * radiusFraction * Math.cos(azimuth)
                    readonly property real baseY: 8.6 * radiusFraction * Math.sin(azimuth)
                    readonly property real drift: avatar.angle * 2 + azimuth
                    readonly property real offsetX: baseX + 0.55 * Math.sin(drift)
                    readonly property real offsetY: baseY + 0.55 * Math.cos(drift * 2)
                    readonly property real restOpacity: 0.42 + 0.34 * Math.sqrt(1 - radiusFraction * radiusFraction)
                    readonly property real projection: offsetX * pointCloud.directionX + offsetY * pointCloud.directionY
                    readonly property real glow: avatar.working ? Math.max(0, 1 - Math.abs(projection - pointCloud.waveCenter) / 4) : 0

                    x: 12 + offsetX - width / 2
                    y: 12 + offsetY - height / 2
                    width: 1.8
                    height: width
                    radius: width / 2
                    color: Qt.tint(avatar.tint, Qt.rgba(1, 1, 1, 0.6 * glow))
                    opacity: restOpacity + (1 - restOpacity) * glow
                }
            }
        }
    }
}
