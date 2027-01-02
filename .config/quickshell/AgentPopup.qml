pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell

PopupWindow {
    id: popup

    required property Item trigger
    required property var agents
    required property real avatarPhase

    function connectAgent(agent: var): void {
        const command = ["env", "OPENCODE_PASSWORD=opencode", "alacritty", "-e", "sh", "-c",
            'opencode "$@" || { status=$?; printf "\\nOpenCode exited with status %s. Press Enter to close. " "$status"; read -r _; exit "$status"; }',
            "opencode", "--server", agent.address, "--continue"];
        // Use the container's startup project because the client can reject paths that only exist in the container.
        if (agent.directory && !agent.containerName)
            command.push(agent.directory);
        Quickshell.execDetached(command);
        visible = false;
    }

    // qmllint disable missing-property
    anchor.item: trigger
    anchor.edges: Edges.Bottom
    anchor.gravity: Edges.Bottom
    // qmllint enable missing-property
    grabFocus: true
    visible: false
    implicitWidth: 420
    implicitHeight: body.implicitHeight + 24
    color: "transparent"
    onVisibleChanged: if (visible) body.forceActiveFocus()

    Rectangle {
        anchors.fill: parent
        radius: 15
        color: "#242e42"
        border.color: "#24dcdfe1"

        ColumnLayout {
            id: body
            anchors.fill: parent
            anchors.margins: 12
            spacing: 8
            Keys.onEscapePressed: popup.visible = false

            Label {
                text: "OpenCode instances"
                color: "#dcdfe1"
                font.pixelSize: 17
                font.bold: true
            }

            Label {
                visible: popup.agents.length === 0
                text: "No connected instances"
                color: "#cbd5e1"
            }

            ScrollView {
                visible: popup.agents.length > 0
                Layout.fillWidth: true
                Layout.preferredHeight: Math.min(list.count * (list.rowHeight + list.spacing) - list.spacing, 300)
                contentWidth: availableWidth
                clip: true

                ListView {
                    id: list
                    readonly property int rowHeight: 45
                    model: popup.agents
                    spacing: 5

                    delegate: RowLayout {
                        id: row
                        required property var modelData
                        width: list.width - 12
                        height: list.rowHeight

                        AgentAvatar {
                            agent: row.modelData
                            phase: popup.visible ? popup.avatarPhase : 0
                            Layout.preferredWidth: 32
                            Layout.preferredHeight: 32
                        }

                        ColumnLayout {
                            Layout.fillWidth: true
                            spacing: 2
                            Label {
                                Layout.fillWidth: true
                                text: row.modelData.name
                                Accessible.description: row.modelData.state === "running" ? "Working" : "Idle"
                                textFormat: Text.PlainText
                                elide: Text.ElideRight
                                color: "#dcdfe1"
                            }
                            Label {
                                Layout.fillWidth: true
                                text: row.modelData.address || "Address unavailable"
                                textFormat: Text.PlainText
                                elide: Text.ElideRight
                                color: "#9ba7b9"
                            }
                        }

                        Button {
                            text: "Connect"
                            enabled: !!row.modelData.address
                            Accessible.name: "Connect to " + row.modelData.name
                            onClicked: popup.connectAgent(row.modelData)
                        }
                    }
                }
            }
        }
    }
}
