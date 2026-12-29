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
#include <QAbstractSpinBox>
#include <QCloseEvent>
#include <QComboBox>
#include <QFileDialog>
#include <QPushButton>
#include <QScrollArea>
#include "lisptools/lisptrial.h"
#include "llm/llm.h"
#include "utility.h"
#include "widgets/cachemanager.h"
#include "widgets/helplog.h"
#include "widgets/logfiles.h"
#include "widgets/spelling.h"

// Default poll rates in Hz of realtime data, app data, IMU data and BMS data
static const double pollDefaults[] = {50.0, 50.0, 50.0, 10.0};

static Preferences *sWindow = nullptr;

Preferences::Preferences(QWidget *parent) :
    QDialog(parent),
    ui(new Ui::Preferences)
{
    mVesc = nullptr;
    sWindow = this;

#ifdef HAS_GAMEPAD
    mGamepad = nullptr;
    mUseGamepadControl = false;
#endif

    mTimer = new QTimer(this);
    mTimer->start(100);
    connect(mTimer, SIGNAL(timeout()),
            this, SLOT(timerSlot()));

    ui->setupUi(this);
    ui->sectionList->setProperty("sections", true);
    ui->sectionList->setIconSize(QSize(18, 18));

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
    ui->checkLispBox->setChecked(mSettings.value("scripting/checkLisp", true).toBool());
    ui->runButtonBox->setChecked(mSettings.value("scripting/runButton", true).toBool());
    ui->runButtonBox->setVisible(LispTrial::isAvailable());
    ui->runButtonHint->setVisible(LispTrial::isAvailable());
    ui->lispServerBox->setChecked(mSettings.value("scripting/lispServer", false).toBool());
    ui->lispServerPortBox->setValue(mSettings.value("scripting/lispServerPort", 65103).toInt());
    ui->replMaxLineBox->setValue(mSettings.value("scripting/replMaxLines", 5000).toInt());

    ui->spellingBox->addItem(tr("Off"), Spelling::NoCheck);
    ui->spellingBox->addItem(tr("Dictionary"), Spelling::WithDictionary);
    if (Llm::isBuilt()) {
        ui->spellingBox->addItem(tr("Dictionary and Language Model"), Spelling::WithModel);
        ui->spellingHint->setText(ui->spellingHint->text() + " " +
                                  tr("The language model finds mistakes in the grammar too. It is only used while it runs, "
                                     "and when it is on a server the comments are sent there."));
    }
    // Without the model its choice is the dictionary
    ui->spellingBox->setCurrentIndex(qMin(int(Spelling::mode()), ui->spellingBox->count() - 1));
    connect(ui->spellingBox, QOverload<int>::of(&QComboBox::activated), this, [this]() {
        Spelling::setMode(Spelling::Mode(ui->spellingBox->currentData().toInt()));
    });

    ui->feedbackLayout->addWidget(new LogFiles(tr("Help"), []() { return HelpLog::files(HelpLog::ending); },
                                               tr("Export as Text..."),
                                               QOverload<QWidget*, QString*>::of(&HelpLog::exportText)));

    if (auto log = Llm::newLogGroup()) {
        ui->feedbackPageLayout->insertWidget(1, log);
    }

    connect(ui->sectionList, &QListWidget::currentRowChanged, this, &Preferences::showPage);
    connect(ui->closeButton, &QPushButton::clicked, this, &Preferences::close);
    // The pages from the layout file leave the stack for one of these, so that the rows of both are the same
    setPage(addPage(Interface, tr("Interface"), "icons/Fit to Screen-96.png"), ui->interfacePage);
    setPage(addPage(Connection, tr("Connection"), "icons/Connected-96.png"), ui->connectionPage);
    setPage(addPage(Folders, tr("Folders"), "icons/Open Folder-96.png"), ui->foldersPage);
#ifdef HAS_GAMEPAD
    setPage(addPage(Gamepads, tr("Gamepad"), "icons/Controller-96.png"), ui->gamepadPage);
#else
    delete ui->gamepadPage;
#endif
    setPage(addPage(Scripting, tr("Scripting"), "icons/Console-96.png"), ui->scriptingPage);
    if (Llm::isBuilt()) {
        addPage(LanguageModel, tr("Language Model"), "icons/Electronics-96.png", &Llm::newModelPage);
        addPage(LispAssistant, tr("Lisp Assistant"), "icons/Wizard-96.png", &Llm::newAssistantPage);
    }
    setPage(addPage(Feedback, tr("Feedback and Logs"), "icons/icons8-edit-96.png"), ui->feedbackPage);
    addPage(CachedFiles, tr("Cached Files"), "icons/Download-96.png", [this]() { return new CacheManager(mVesc); });
    ui->sectionList->setFixedWidth(ui->sectionList->sizeHintForColumn(0) + 2 * ui->sectionList->frameWidth());

    saveSettingsChanged();
}

Preferences::~Preferences()
{
    sWindow = nullptr;
    saveSettingsChanged();
    delete ui;
}

void Preferences::showWindow()
{
    if (sWindow) {
        if (sWindow->ui->sectionList->currentRow() < 0) {
            sWindow->ui->sectionList->setCurrentRow(0);
        }
        sWindow->show();
        sWindow->raise();
        sWindow->activateWindow();
    }
}

void Preferences::showSection(Section section)
{
    if (sWindow) {
        auto list = sWindow->ui->sectionList;
        for (int i = 0;i < list->count();i++) {
            if (list->item(i)->data(Qt::UserRole).toInt() == section) {
                list->setCurrentRow(i);
            }
        }
    }
    showWindow();
}

// A page scrolls when it is higher than the window, so that every section can be opened in a window of any size
QScrollArea *Preferences::addPage(Section section, const QString &name, const QString &icon)
{
    // Without one for it, the icon of the open section gets the tint of a selection
    QIcon plain = Utility::getIcon(icon);
    plain.addPixmap(plain.pixmap(ui->sectionList->iconSize(), devicePixelRatio()), QIcon::Selected);
    auto item = new QListWidgetItem(plain, name, ui->sectionList);
    item->setData(Qt::UserRole, section);
    auto area = new QScrollArea;
    area->setWidgetResizable(true);
    area->setFrameShape(QFrame::NoFrame);
    area->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    ui->pages->addWidget(area);
    return area;
}

void Preferences::addPage(Section section, const QString &name, const QString &icon, const std::function<QWidget*()> &newPage)
{
    addPage(section, name, icon);
    mNewPage.insert(ui->sectionList->count() - 1, newPage);
}

void Preferences::setPage(QScrollArea *area, QWidget *page)
{
    area->setWidget(page);
    page->show();
    // Enter in a field is for the field. Without a default button it does not press one.
    for (auto button: page->findChildren<QPushButton*>()) {
        button->setAutoDefault(false);
    }
    // The wheel scrolls the page, and only changes a value after a click on it
    for (auto w: page->findChildren<QWidget*>()) {
        if (qobject_cast<QAbstractSpinBox*>(w) || qobject_cast<QComboBox*>(w)) {
            w->setFocusPolicy(Qt::StrongFocus);
            w->installEventFilter(this);
        }
    }
}

void Preferences::showPage(int row)
{
    auto area = qobject_cast<QScrollArea*>(ui->pages->widget(row));
    if (mNewPage.contains(row)) {
        setPage(area, mNewPage.take(row)());
    }
    ui->pages->setCurrentWidget(area);
    ui->titleLabel->setText(ui->sectionList->item(row)->text());
}

bool Preferences::eventFilter(QObject *object, QEvent *event)
{
    if (event->type() == QEvent::Wheel && !static_cast<QWidget*>(object)->hasFocus()) {
        event->ignore();
        return true;
    }
    return QDialog::eventFilter(object, event);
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
    emit settingsSaved();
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

    QDialog::showEvent(event);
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
    mSettings.setValue("scripting/checkLisp", ui->checkLispBox->isChecked());
    mSettings.setValue("scripting/runButton", ui->runButtonBox->isChecked());
    mSettings.setValue("scripting/lispServer", ui->lispServerBox->isChecked());
    mSettings.setValue("scripting/lispServerPort", ui->lispServerPortBox->value());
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
