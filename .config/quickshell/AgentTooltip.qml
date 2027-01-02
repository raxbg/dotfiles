pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts

ColumnLayout {
    id: tooltip

    required property var agents
    required property real avatarPhase
    spacing: 10

    component TooltipText: Text {
        Layout.fillWidth: true
        wrapMode: Text.Wrap
        color: "#dcdfe1"
        font.family: "JetBrainsMono Nerd Font"
        font.pixelSize: 13
        lineHeight: 1.2
    }

    Repeater {
        model: tooltip.agents
        delegate: ColumnLayout {
            id: entry
            required property var modelData
            Layout.fillWidth: true
            spacing: 2

            RowLayout {
                spacing: 6

                AgentAvatar {
                    agent: entry.modelData
                    phase: tooltip.avatarPhase
                    Layout.preferredWidth: 20
                    Layout.preferredHeight: 20
                }

                TooltipText {
                    text: entry.modelData.name
                    textFormat: Text.PlainText
                    font.bold: true
                }
            }

            TooltipText {
                Layout.leftMargin: 26
                visible: text !== ""
                textFormat: Text.StyledText
                text: {
                    const agent = entry.modelData;
                    const port = agent.port ? "OpenCode port: " + agent.port : "";
                    return [agent.tooltip, port].filter(Boolean).join("<br>").replace(/\n/g, "<br>");
                }
            }
        }
    }
}
