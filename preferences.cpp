/*
    Copyright 2016 - 2019 Benjamin Vedder	benjamin@vedder.se

    This file is part of VESC Tool.

    VESC Tool is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    VESC Tool is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
    */

#include "preferences.h"
#include "ui_preferences.h"
#include <QDebug>
#include <cmath>
#include <QFileDialog>
#include "utility.h"

// Default poll rates in Hz of realtime data, app data, IMU data and BMS data
static const double pollDefaults[] = {50.0, 50.0, 50.0, 10.0};

Preferences::Preferences(QWidget *parent) :
    QDialog(parent),
    ui(new Ui::Preferences)
{
    mVesc = nullptr;

#ifdef HAS_GAMEPAD
    mGamepad = nullptr;
    mUseGamepadControl = false;
#endif

    mTimer = new QTimer(this);
    mTimer->start(100);
    connect(mTimer, SIGNAL(timeout()),
            this, SLOT(timerSlot()));

    ui->setupUi(this);

    ui->pollRestoreButton->setIcon(Utility::getIcon("icons/Restart-96.png"));
    ui->pathScriptInputChooseButton->setIcon(Utility::getIcon("icons/Open Folder-96.png"));
    ui->pathRtLogChooseButton->setIcon(Utility::getIcon("icons/Open Folder-96.png"));
    ui->pathScriptOutputChooseButton->setIcon(Utility::getIcon("icons/Open Folder-96.png"));
    ui->jsConnectButton->setIcon(Utility::getIcon("icons/Connected-96.png"));
    ui->jsScanButton->setIcon(Utility::getIcon("icons/Connected-96.png"));
    ui->jsConf1Button->setIcon(Utility::getIcon("icons/Horizontal Settings Mixer-96.png"));
    ui->jsConf2Button->setIcon(Utility::getIcon("icons/Horizontal Settings Mixer-96.png"));
    ui->jsConf3Button->setIcon(Utility::getIcon("icons/Horizontal Settings Mixer-96.png"));
    ui->jsConf4Button->setIcon(Utility::getIcon("icons/Horizontal Settings Mixer-96.png"));
    ui->jsResetConfigButton->setIcon(Utility::getIcon("icons/Restart-96.png"));
    ui->pathLocalLogChooseButton->setIcon(Utility::getIcon("icons/Open Folder-96.png"));
    ui->estopNoteIcon->setPixmap(Utility::getIcon("icons/About-96.png"));
    ui->pollNoteIcon->setPixmap(Utility::getIcon("icons/About-96.png"));
    ui->pollNoteLabel->setText(tr("Each rate can be set from %1 to %2 Hz. Defaults: RT %3, App %4, IMU %5, BMS %6 Hz.").
                               arg(ui->pollRtDataBox->minimum()).arg(ui->pollRtDataBox->maximum()).
                               arg(pollDefaults[0]).arg(pollDefaults[1]).arg(pollDefaults[2]).arg(pollDefaults[3]));

    ui->uiScaleBox->setValue(mSettings.value("app_scale_factor", 1.0).toDouble());
    ui->uiPlotWidthBox->setValue(mSettings.value("plot_line_width",4.0).toDouble());
    ui->pathRtLogEdit->setText(mSettings.value("path_rt_log", "./log").toString());
    ui->pathScriptInputEdit->setText(mSettings.value("path_script_input", "./log").toString());
    ui->pathScriptOutputEdit->setText(mSettings.value("path_script_output", "./log").toString());
    ui->pathLocalLogEdit->setText(mSettings.value("path_local_log", "./log_local").toString());
    ui->pollRtDataBox->setValue(mSettings.value("poll_rate_rt_data", pollDefaults[0]).toDouble());
    ui->pollAppDataBox->setValue(mSettings.value("poll_rate_app_data", pollDefaults[1]).toDouble());
    ui->pollImuDataBox->setValue(mSettings.value("poll_rate_imu_data", pollDefaults[2]).toDouble());
    ui->pollBmsDataBox->setValue(mSettings.value("poll_rate_bms_data", pollDefaults[3]).toDouble());
    // Theme indices: odd is light, from 2 on classic
    ui->themeBox->setCurrentIndex((Utility::isDarkMode() ? 0 : 1) + (mSettings.value("classicColors", false).toBool() ? 2 : 0));
    ui->estopTimeBox->setValue(mSettings.value("estop_ms", 5000).toInt());

#ifdef HAS_GAMEPAD
    if (mSettings.contains("js_is_configured")) {
        ui->jsConfigOkBox->setChecked(mSettings.value("js_is_configured").toBool());
    }
    if (mSettings.contains("js_is_inverted")) {
        ui->jsInvertedBox->setChecked(mSettings.value("js_is_inverted").toBool());
    }
    if (mSettings.contains("js_is_bidirectional")) {
        ui->jsBidirectionalBox->setChecked(mSettings.value("js_is_bidirectional").toBool());
    }
    if (mSettings.contains("js_axis")) {
        ui->jseAxisBox->setCurrentIndex(mSettings.value("js_axis").toInt());
    }
    if (mSettings.contains("js_control_type")) {
        ui->jsControlTypeBox->setCurrentIndex(mSettings.value("js_control_type").toInt());
    }
    if (mSettings.contains("js_current_min")) {
        ui->jsCurrentMinBox->setValue(mSettings.value("js_current_min").toDouble());
    }
    if (mSettings.contains("js_current_max")) {
        ui->jsCurrentMaxBox->setValue(mSettings.value("js_current_max").toDouble());
    }
    if (mSettings.contains("js_erpm_min")) {
        ui->jsErpmMinBox->setValue(mSettings.value("js_erpm_min").toDouble());
    }
    if (mSettings.contains("js_erpm_max")) {
        ui->jsErpmMaxBox->setValue(mSettings.value("js_erpm_max").toDouble());
    }
    if (mSettings.contains("js_range_min")) {
        ui->jsMinBox->setValue(mSettings.value("js_range_min").toDouble());
    }
    if (mSettings.contains("js_range_max")) {
        ui->jsMaxBox->setValue(mSettings.value("js_range_max").toDouble());
    }

    if (mSettings.contains("js_name")) {
        ui->jsListBox->clear();
        auto gamepads = Gamepad::connectedGamepads();
        for (auto g: gamepads) {
            auto name = Gamepad::gamepadName(g);
            ui->jsListBox->addItem(name, g);
            if (name == mSettings.value("js_name").toString()) {
                if (mGamepad) {
                    mGamepad->deleteLater();
                }
                mGamepad = new Gamepad(g, this);
                mGamepad->setAxisMapString(mSettings.value("js_axis_map").toString());
            }
        }
    }

    connect(ui->jsConf1Button, &QPushButton::clicked, [=]() { if (mGamepad) mGamepad->startConfigureAxis(0); });
    connect(ui->jsConf2Button, &QPushButton::clicked, [=]() { if (mGamepad) mGamepad->startConfigureAxis(1); });
    connect(ui->jsConf3Button, &QPushButton::clicked, [=]() { if (mGamepad) mGamepad->startConfigureAxis(2); });
    connect(ui->jsConf4Button, &QPushButton::clicked, [=]() { if (mGamepad) mGamepad->startConfigureAxis(3); });
#endif

    ui->uploadContentEditorButton->setChecked(mSettings.value("scripting/uploadContentEditor", true).toBool());
    ui->uploadContentFileButton->setChecked(!mSettings.value("scripting/uploadContentEditor", true).toBool());
    ui->reconnectCanBox->setChecked(mSettings.value("reconnectLastCan", true).toBool());
    ui->reduceLispBox->setChecked(mSettings.value("reduceLisp", false).toBool());
    ui->compileLispBox->setChecked(mSettings.value("compileLisp", true).toBool());
    ui->replMaxLineBox->setValue(mSettings.value("scripting/replMaxLines", 5000).toInt());

    connect(ui->tabWidget, &QTabWidget::currentChanged, this, [this] {
        QTimer::singleShot(0, this, &Preferences::fitToTab);
    });

    saveSettingsChanged();
}

Preferences::~Preferences()
{
    saveSettingsChanged();
    delete ui;
}

VescInterface *Preferences::vesc() const
{
    return mVesc;
}

void Preferences::setVesc(VescInterface *vesc)
{
    mVesc = vesc;

    if (mVesc) {
        ui->useImperialBox->setChecked(vesc->useImperialUnits());

        connect(mVesc, &VescInterface::useImperialUnitsChanged,
                [this](bool useImperialUnits) {
            ui->useImperialBox->setChecked(useImperialUnits);
        });
    }
}

void Preferences::setUseGamepadControl(bool useControl)
{
#ifdef HAS_GAMEPAD
    if (ui->jsConfigOkBox->isChecked()) {
        if (mGamepad) {
            mUseGamepadControl = useControl;
        } else {
            mVesc->emitMessageDialog("Gamepad Control",
                                     "No recognized gamepad is connected.",
                                     false, false);
        }
    } else if (mVesc) {
        mVesc->emitMessageDialog("Gamepad Control",
                                 "Gamepad control is not configured. Go to Settings->Gamepad to configure it.",
                                 false, false);
    }
#else
    (void)useControl;
#endif
}

bool Preferences::isUsingGamepadControl()
{
#ifdef HAS_GAMEPAD
    return mUseGamepadControl;
#else
    return false;
#endif
}

void Preferences::closeEvent(QCloseEvent *event)
{
    if (ui->themeBox->currentIndex() != mLastTheme) {
        mVesc->emitMessageDialog("Theme Changed",
                                 "Please restart VESC Tool for the theme changes to take effect.",
                                 false, false);
    }

    if (!Utility::almostEqual(mLastScaling,
                              mSettings.value("app_scale_factor", 1.0).toDouble(), 0.001)) {
        mVesc->emitMessageDialog("Scaling Changed",
                                 "Please restart VESC Tool for the scaling change to take effect.",
                                 false, false);
    }

    saveSettingsChanged();
    event->accept();
}

void Preferences::reject()
{
    close();
}

void Preferences::showEvent(QShowEvent *event)
{
    if (mVesc) {
        ui->loadQmlUiConnectBox->setChecked(mVesc->getLoadQmlUiOnConnect());
        ui->qmlUiAskBox->setChecked(mVesc->askQmlLoad());
        ui->qmlUiShowBox->setChecked(mVesc->showQmlUiOnConnect());
        ui->showFwUpdateBox->setChecked(mVesc->showFwUpdateAvailable());
    }

    QTimer::singleShot(0, this, &Preferences::fitToTab);
    event->accept();
}

void Preferences::timerSlot()
{
#ifdef HAS_GAMEPAD
    if (mGamepad) {
        mGamepad->update();
        ui->jsAxis1Bar->setValue(mGamepad->axisLeftX() * 1000.0);
        ui->jsAxis2Bar->setValue(mGamepad->axisLeftY() * 1000.0);
        ui->jsAxis3Bar->setValue(mGamepad->axisRightX() * 1000.0);
        ui->jsAxis4Bar->setValue(mGamepad->axisRightY() * 1000.0);

        double ax = 0.0;
        if (ui->jseAxisBox->currentIndex() == 0) {
            ax = mGamepad->axisLeftX() * 1000.0;
        } else if (ui->jseAxisBox->currentIndex() == 1) {
            ax = mGamepad->axisLeftY() * 1000.0;
        } else if (ui->jseAxisBox->currentIndex() == 2) {
            ax = mGamepad->axisRightX() * 1000.0;
        } else if (ui->jseAxisBox->currentIndex() == 3) {
            ax = mGamepad->axisRightY() * 1000.0;
        }

        if (ui->jsInvertedBox->isChecked()) {
            ax = -ax;
        }

        double input = Utility::map(ax,
                                    ui->jsMinBox->value(), ui->jsMaxBox->value(),
                                    ui->jsBidirectionalBox->isChecked() ? -1.0 : 0.0, 1.0);
        double range = 0.0;
        int decimals = 2;
        QString name = "Undefined";
        QString unit = "";
        int ctrlt = ui->jsControlTypeBox->currentIndex();
        if (ctrlt == 0 || ctrlt == 1) {
            range = input >= 0 ? fabs(ui->jsCurrentMaxBox->value()) : fabs(ui->jsCurrentMinBox->value());
            input *= range;
            name = "Current";
            unit = " A";

            if (mVesc && mUseGamepadControl) {
                if (ctrlt == 0 || input > 0) {
                    mVesc->commands()->setCurrent(input);
                } else {
                    mVesc->commands()->setCurrentBrake(input);
                }
            }
        } else if (ctrlt == 2) {
            range = 1.0;
            input *= range;
            name = "Duty";
            unit = "";

            if (mVesc && mUseGamepadControl) {
                mVesc->commands()->setDutyCycle(input);
            }
        } else if (ctrlt == 3) {
            range = input >= 0 ? fabs(ui->jsErpmMaxBox->value()) : fabs(ui->jsErpmMinBox->value());
            input *= range;
            name = "Speed";
            unit = " ERPM";
            decimals = 0;

            if (mVesc && mUseGamepadControl) {
                mVesc->commands()->setRpm(input);
            }
        } else if (ctrlt == 4) {
            range = 360.0;
            input *= range;
            name = "Position";
            unit = " Degrees";
            decimals = 1;

            if (mVesc && mUseGamepadControl) {
                mVesc->commands()->setPos(input);
            }
        }

        ui->jsDisp->setRange(range);
        ui->jsDisp->setUnit(unit);
        ui->jsDisp->setName(name);
        ui->jsDisp->setVal(input);
        ui->jsDisp->setDecimals(decimals);

        if (!mGamepad->isConnected()) {
            mGamepad->deleteLater();
            mGamepad = nullptr;
        }
    }
#endif
}

void Preferences::fitToTab()
{
    // The dialog takes the height of the open tab, so that a short tab does not leave an empty window
    QWidget *page = ui->tabWidget->currentWidget();
    for (int i = 0;i < ui->tabWidget->count();i++) {
        ui->tabWidget->widget(i)->setSizePolicy(QSizePolicy::Preferred,
                                                ui->tabWidget->widget(i) == page ?
                                                    QSizePolicy::Preferred : QSizePolicy::Ignored);
    }
    ui->tabWidget->updateGeometry();
    layout()->activate();

    int pageHeight = page->hasHeightForWidth() ?
                page->heightForWidth(page->width()) : page->minimumSizeHint().height();
    resize(width(), height() - page->height() + pageHeight);
}

void Preferences::on_uiScaleBox_valueChanged(double arg1)
{
    mSettings.setValue("app_scale_factor", arg1);
}

void Preferences::on_uiPlotWidthBox_valueChanged(double arg1)
{
    mSettings.setValue("plot_line_width", arg1);
}

void Preferences::on_jsScanButton_clicked()
{
#ifdef HAS_GAMEPAD
    ui->jsListBox->clear();
    auto gamepads = Gamepad::connectedGamepads();
    for (auto g: gamepads) {
        ui->jsListBox->addItem(Gamepad::gamepadName(g), g);
    }
#endif
}

void Preferences::on_jsConnectButton_clicked()
{
#ifdef HAS_GAMEPAD
    QVariant item = ui->jsListBox->currentData();
    if (item.isValid()) {
        if (mGamepad) {
            mGamepad->deleteLater();
        }
        mGamepad = new Gamepad(item.toInt(), this);
        mGamepad->setAxisMapString(mSettings.value("js_axis_map").toString());
    }
#endif
}

void Preferences::on_jsResetConfigButton_clicked()
{
#ifdef HAS_GAMEPAD
    if (mGamepad) {
        mGamepad->resetConfiguration();
    }
#endif
}

void Preferences::on_loadQmlUiConnectBox_toggled(bool checked)
{
    if (mVesc) {
        mVesc->setLoadQmlUiOnConnect(checked);
    }
}

void Preferences::on_qmlUiAskBox_toggled(bool checked)
{
    if (mVesc) {
        mVesc->setAskQmlLoad(checked);
    }
}

void Preferences::on_qmlUiShowBox_toggled(bool checked)
{
    if (mVesc) {
        mVesc->setShowQmlUiOnConnect(checked);
    }
}

void Preferences::on_pathRtLogChooseButton_clicked()
{
    QString dir = QFileDialog::getExistingDirectory(this, "Choose RT log output directory");
    if (!dir.isEmpty()) {
        ui->pathRtLogEdit->setText(dir);
    }
}

void Preferences::on_pathScriptInputChooseButton_clicked()
{
    QString dir = QFileDialog::getExistingDirectory(this, "Choose script input file directory");
    if (!dir.isEmpty()) {
        ui->pathScriptInputEdit->setText(dir);
    }
}

void Preferences::on_pathRtLogEdit_textChanged(const QString &arg1)
{
    mSettings.setValue("path_rt_log", arg1);
    mSettings.sync();
}

void Preferences::on_pathScriptInputEdit_textChanged(const QString &arg1)
{
    mSettings.setValue("path_script_input", arg1);
    mSettings.sync();
}

void Preferences::on_pathScriptOutputChooseButton_clicked()
{
    QString dir = QFileDialog::getExistingDirectory(this, "Choose script output file directory");
    if (!dir.isEmpty()) {
        ui->pathScriptOutputEdit->setText(dir);
    }
}

void Preferences::on_pathScriptOutputEdit_textChanged(const QString &arg1)
{
    mSettings.setValue("path_script_output", arg1);
    mSettings.sync();
}

void Preferences::on_pollRtDataBox_valueChanged(double arg1)
{
    mSettings.setValue("poll_rate_rt_data", arg1);
    mSettings.sync();
}

void Preferences::on_pollAppDataBox_valueChanged(double arg1)
{
    mSettings.setValue("poll_rate_app_data", arg1);
    mSettings.sync();
}

void Preferences::on_pollImuDataBox_valueChanged(double arg1)
{
    mSettings.setValue("poll_rate_imu_data", arg1);
    mSettings.sync();
}

void Preferences::on_pollBmsDataBox_valueChanged(double arg1)
{
    mSettings.setValue("poll_rate_bms_data", arg1);
    mSettings.sync();
}

void Preferences::on_pollRestoreButton_clicked()
{
    ui->pollRtDataBox->setValue(pollDefaults[0]);
    ui->pollAppDataBox->setValue(pollDefaults[1]);
    ui->pollImuDataBox->setValue(pollDefaults[2]);
    ui->pollBmsDataBox->setValue(pollDefaults[3]);
}

void Preferences::on_themeBox_currentIndexChanged(int index)
{
    Utility::setDarkMode(index % 2 == 0);
}

void Preferences::on_okButton_clicked(){
    close();
}

void Preferences::saveSettingsChanged()
{
#ifdef HAS_GAMEPAD
    mSettings.setValue("js_is_configured", ui->jsConfigOkBox->isChecked());
    mSettings.setValue("js_is_inverted", ui->jsInvertedBox->isChecked());
    mSettings.setValue("js_is_bidirectional", ui->jsBidirectionalBox->isChecked());
    mSettings.setValue("js_axis", ui->jseAxisBox->currentIndex());
    mSettings.setValue("js_control_type", ui->jsControlTypeBox->currentIndex());
    mSettings.setValue("js_current_min", ui->jsCurrentMinBox->value());
    mSettings.setValue("js_current_max", ui->jsCurrentMaxBox->value());
    mSettings.setValue("js_erpm_min", ui->jsErpmMinBox->value());
    mSettings.setValue("js_erpm_max", ui->jsErpmMaxBox->value());
    mSettings.setValue("js_range_min", ui->jsMinBox->value());
    mSettings.setValue("js_range_max", ui->jsMaxBox->value());
    if (mGamepad) {
        mSettings.setValue("js_name", mGamepad->name());
        mSettings.setValue("js_axis_map", mGamepad->axisMapString());
    }
#endif

    mLastScaling = mSettings.value("app_scale_factor", 1.0).toDouble();
    mLastTheme = ui->themeBox->currentIndex();
    mSettings.setValue("classicColors", mLastTheme >= 2);
    mSettings.setValue("scripting/uploadContentEditor", ui->uploadContentEditorButton->isChecked());
    mSettings.setValue("reconnectLastCan", ui->reconnectCanBox->isChecked());
    mSettings.setValue("reduceLisp", ui->reduceLispBox->isChecked());
    mSettings.setValue("compileLisp", ui->compileLispBox->isChecked());
    mSettings.setValue("scripting/replMaxLines", ui->replMaxLineBox->value());

    mSettings.sync();
}

void Preferences::on_useImperialBox_toggled(bool checked)
{
    if (mVesc) {
        mVesc->setUseImperialUnits(checked);
        mVesc->commands()->emitEmptySetupValues();
    }
}

void Preferences::on_showFwUpdateBox_toggled(bool checked)
{
    if (mVesc) {
        mVesc->setShowFwUpdateAvailable(checked);
    }
}

void Preferences::on_estopTimeBox_valueChanged(int arg1)
{
    mSettings.setValue("estop_ms", arg1);
    mSettings.sync();
}

void Preferences::on_pathLocalLogChooseButton_clicked()
{
    QString dir = QFileDialog::getExistingDirectory(this, "Choose local log output file directory");
    if (!dir.isEmpty()) {
        ui->pathLocalLogEdit->setText(dir);
    }
}

void Preferences::on_pathLocalLogEdit_textChanged(const QString &arg1)
{
    mSettings.setValue("path_local_log", arg1);
    mSettings.sync();
}
