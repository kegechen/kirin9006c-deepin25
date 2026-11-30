// Copyright (C) 2023-2026 UnionTech Software Technology Co., Ltd.
// SPDX-License-Identifier: Apache-2.0 OR LGPL-3.0-only OR GPL-2.0-only OR GPL-3.0-only
//
// kirin9006c-deepin25：treeland 0.11.0 自带 qml/SessionList.qml 的修正版。
// 用不同文件名（SessionListHisi.qml）避免在 Qt Quick AOT 缓存里和插件自带的同名 QML 撞上；
// qmldir 里把 SessionList 指到这里。
// 原版 delegate 里的图标 Rectangle 没写 color（默认白色），Image 的 source 又被注释掉，
// 于是每个会话项左边都是一个白方块。这里透明化底框，再画一个显示器轮廓的会话图标。
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls
import QtQuick.Shapes
import Treeland

Popup {
    id: popup
    modal: true
    width: 220
    height: 280
    objectName: "LoginScreenSessionListPopup"

    ListView {
        id: list
        spacing: 1
        width: parent.width - 20
        height: parent.height - 20
        x: 10
        y: 10
        clip: true
        model: SessionModel
        ScrollBar.vertical: ScrollBar {
            id: verticalScrollBar
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            policy: ScrollBar.AlwaysOn
        }
        delegate: Item {
            required property string name
            required property int index
            width: parent.width
            height: 60
            MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                propagateComposedEvents: true
                onEntered: background.color = Qt.rgba(0, 129/255, 255/255, 0.9)
                onExited: background.color = Qt.rgba(0, 0, 0, 0.05)
                onClicked: (mouse) => {
                    mouse.accepted = false
                    SessionModel.currentIndex = index
                    popup.close()
                }
            }
            Rectangle {
                id: background
                width: parent.width
                height: parent.height
                color: Qt.rgba(0, 0, 0, 0.05)
                radius: 15
            }
            RowLayout {
                spacing: 5
                anchors.fill: parent
                Rectangle {
                    width: 36
                    height: 36
                    Layout.leftMargin: 5
                    color: "transparent"   // 原版漏了这一行，白方块就是它
                    Shape {
                        width: 24
                        height: 24
                        anchors.centerIn: parent
                        preferredRendererType: Shape.CurveRenderer
                        ShapePath {
                            strokeColor: "white"
                            strokeWidth: 1.5
                            fillColor: "transparent"
                            capStyle: ShapePath.RoundCap
                            joinStyle: ShapePath.RoundJoin
                            // 显示器轮廓 + 底座：treeland / X11 这类“会话”的通用图标
                            PathSvg {
                                path: "M3 4h18a1 1 0 0 1 1 1v11a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1z"
                                      + " M8 21h8 M12 17v4"
                            }
                        }
                    }
                }
                Text {
                    text: name
                    Layout.fillWidth: true
                }
            }
        }
    }
    Component.onCompleted: {
        list.currentIndex = SessionModel.currentIndex
    }
}
