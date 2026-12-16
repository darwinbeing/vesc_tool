/*
    Unit tests for the SDL3 gamepad backend (gamepad.h/.cpp).

    They need no hardware: SDL3 provides virtual joysticks. The test attaches
    a virtual gamepad with the six standard gamepad axes, moves its axes and
    checks what the Gamepad class reports, the way Preferences uses it.
*/

#include <QtTest>
#include <QSignalSpy>
#include <SDL3/SDL.h>

#include "gamepad.h"

namespace {
const char *const kPadName = "VESC Tool Test Pad";

// Physical axis indices of the virtual pad: SDL lays the axes out in the
// order of the gamepad axis bits in axis_mask.
enum PhysAxis { PhysLeftX = 0, PhysLeftY = 1, PhysRightX = 2, PhysRightY = 3,
                PhysLeftTrigger = 4, PhysRightTrigger = 5 };
}

class TestGamepad : public QObject
{
    Q_OBJECT

private:
    SDL_JoystickID mId = 0;
    SDL_Joystick *mJs = nullptr;   // handle used to drive the virtual axes

    void attachPad();
    void detachPad();
    void setAxis(int physAxis, Sint16 value);

private slots:
    void initTestCase();
    void init();
    void cleanup();
    void cleanupTestCase();

    void enumerationListsThePad();
    void openedPadReportsNameAndConnection();
    void unknownDeviceIsHarmless();
    void axesReadScaledValues_data();
    void axesReadScaledValues();
    void eachGetterReadsItsOwnAxis();
    void configureAxisCapturesTheMovedAxis();
    void configureIgnoresSmallMovements();
    void configureComparesAgainstTheStartPosition();
    void resetConfigurationRestoresTheDefaultMapping();
    void axisMapStringRoundTrip();
    void malformedAxisMapIsIgnored();
    void overrideToMissingAxisFallsBackToDefault();
    void detachIsReportedAsDisconnected();
};

void TestGamepad::initTestCase()
{
    QVERIFY2(SDL_InitSubSystem(SDL_INIT_GAMEPAD), SDL_GetError());
}

void TestGamepad::cleanupTestCase()
{
    SDL_QuitSubSystem(SDL_INIT_GAMEPAD);
}

void TestGamepad::attachPad()
{
    SDL_VirtualJoystickDesc desc;
    SDL_INIT_INTERFACE(&desc);
    desc.type = SDL_JOYSTICK_TYPE_GAMEPAD;
    desc.naxes = SDL_GAMEPAD_AXIS_COUNT;
    desc.nbuttons = SDL_GAMEPAD_BUTTON_COUNT;
    desc.axis_mask = (1u << SDL_GAMEPAD_AXIS_COUNT) - 1;
    desc.button_mask = (1u << SDL_GAMEPAD_BUTTON_COUNT) - 1;
    desc.name = kPadName;

    mId = SDL_AttachVirtualJoystick(&desc);
    QVERIFY2(mId != 0, SDL_GetError());
    mJs = SDL_OpenJoystick(mId);
    QVERIFY2(mJs, SDL_GetError());
    QVERIFY(SDL_IsGamepad(mId));
}

void TestGamepad::detachPad()
{
    if (mJs) {
        SDL_CloseJoystick(mJs);
        mJs = nullptr;
    }
    if (mId) {
        SDL_DetachVirtualJoystick(mId);
        mId = 0;
    }
    SDL_UpdateJoysticks();
}

void TestGamepad::setAxis(int physAxis, Sint16 value)
{
    QVERIFY(SDL_SetJoystickVirtualAxis(mJs, physAxis, value));
    SDL_UpdateJoysticks();
}

void TestGamepad::init()
{
    attachPad();
}

void TestGamepad::cleanup()
{
    detachPad();
}

void TestGamepad::enumerationListsThePad()
{
    QVERIFY(Gamepad::connectedGamepads().contains(static_cast<int>(mId)));
    QCOMPARE(Gamepad::gamepadName(static_cast<int>(mId)), QString(kPadName));
}

void TestGamepad::openedPadReportsNameAndConnection()
{
    Gamepad pad(static_cast<int>(mId));
    QVERIFY(pad.isConnected());
    QCOMPARE(pad.name(), QString(kPadName));
    QCOMPARE(pad.deviceId(), static_cast<int>(mId));
}

void TestGamepad::unknownDeviceIsHarmless()
{
    Gamepad pad(987654);
    QVERIFY(!pad.isConnected());
    QVERIFY(pad.name().isEmpty());
    QCOMPARE(pad.axisLeftX(), 0.0);
    pad.startConfigureAxis(0);
    QVERIFY(!pad.isConfiguring());
}

void TestGamepad::axesReadScaledValues_data()
{
    QTest::addColumn<int>("raw");
    QTest::addColumn<double>("expected");

    QTest::newRow("centre") << 0 << 0.0;
    QTest::newRow("half") << 16384 << 16384.0 / 32767.0;
    QTest::newRow("full positive") << 32767 << 1.0;
    QTest::newRow("half negative") << -16384 << -16384.0 / 32767.0;
    // SDL's range is -32768..32767; the getters promise -1.0..1.0.
    QTest::newRow("full negative") << -32768 << -1.0;
}

void TestGamepad::axesReadScaledValues()
{
    QFETCH(int, raw);
    QFETCH(double, expected);

    Gamepad pad(static_cast<int>(mId));
    setAxis(PhysLeftX, Sint16(raw));
    QCOMPARE(pad.axisLeftX(), expected);
}

void TestGamepad::eachGetterReadsItsOwnAxis()
{
    Gamepad pad(static_cast<int>(mId));
    setAxis(PhysLeftX, 8000);
    setAxis(PhysLeftY, -12000);
    setAxis(PhysRightX, 20000);
    setAxis(PhysRightY, -30000);
    setAxis(PhysLeftTrigger, 32767);   // not one of the four sticks

    QCOMPARE(pad.axisLeftX(), 8000 / 32767.0);
    QCOMPARE(pad.axisLeftY(), -12000 / 32767.0);
    QCOMPARE(pad.axisRightX(), 20000 / 32767.0);
    QCOMPARE(pad.axisRightY(), -30000 / 32767.0);
}

void TestGamepad::configureAxisCapturesTheMovedAxis()
{
    Gamepad pad(static_cast<int>(mId));
    QSignalSpy spy(&pad, &Gamepad::axisConfigured);

    pad.startConfigureAxis(0);   // logical LeftX
    QVERIFY(pad.isConfiguring());

    setAxis(PhysRightY, 30000);
    pad.update();

    QCOMPARE(spy.count(), 1);
    QCOMPARE(spy.at(0).at(0).toInt(), 0);
    QVERIFY(!pad.isConfiguring());
    QCOMPARE(pad.axisMapString(), QString("0:3"));
    // LeftX now reads the right stick's Y axis.
    QCOMPARE(pad.axisLeftX(), 30000 / 32767.0);
}

void TestGamepad::configureIgnoresSmallMovements()
{
    Gamepad pad(static_cast<int>(mId));
    QSignalSpy spy(&pad, &Gamepad::axisConfigured);

    pad.startConfigureAxis(1);
    setAxis(PhysRightX, 10000);       // below the 16000 capture threshold
    pad.update();
    QCOMPARE(spy.count(), 0);
    QVERIFY(pad.isConfiguring());

    setAxis(PhysRightX, 20000);       // a clear deflection
    pad.update();
    QCOMPARE(spy.count(), 1);
    QCOMPARE(pad.axisMapString(), QString("1:2"));
}

void TestGamepad::configureComparesAgainstTheStartPosition()
{
    Gamepad pad(static_cast<int>(mId));
    QSignalSpy spy(&pad, &Gamepad::axisConfigured);

    // An axis that rests deflected (e.g. a trigger) must not be taken just
    // because it is far from centre.
    setAxis(PhysLeftTrigger, 32767);
    pad.startConfigureAxis(2);
    pad.update();
    QCOMPARE(spy.count(), 0);

    setAxis(PhysLeftY, -25000);
    pad.update();
    QCOMPARE(spy.count(), 1);
    QCOMPARE(pad.axisMapString(), QString("2:1"));
}

void TestGamepad::resetConfigurationRestoresTheDefaultMapping()
{
    Gamepad pad(static_cast<int>(mId));
    pad.setAxisMapString("0:3");
    setAxis(PhysLeftX, 5000);
    setAxis(PhysRightY, 25000);
    QCOMPARE(pad.axisLeftX(), 25000 / 32767.0);

    pad.startConfigureAxis(1);
    pad.resetConfiguration();

    QVERIFY(!pad.isConfiguring());
    QVERIFY(pad.axisMapString().isEmpty());
    QCOMPARE(pad.axisLeftX(), 5000 / 32767.0);
}

void TestGamepad::axisMapStringRoundTrip()
{
    Gamepad pad(static_cast<int>(mId));
    pad.setAxisMapString("0:3,2:1");
    QCOMPARE(pad.axisMapString(), QString("0:3,2:1"));

    // A second instance restores the same mapping from the saved string,
    // as Preferences does with js_axis_map.
    Gamepad restored(static_cast<int>(mId));
    restored.setAxisMapString(pad.axisMapString());
    setAxis(PhysRightY, 11000);
    setAxis(PhysLeftY, -7000);
    QCOMPARE(restored.axisLeftX(), 11000 / 32767.0);
    QCOMPARE(restored.axisRightX(), -7000 / 32767.0);
}

void TestGamepad::malformedAxisMapIsIgnored()
{
    Gamepad pad(static_cast<int>(mId));
    pad.setAxisMapString("garbage,1:,:2,3");
    QVERIFY(pad.axisMapString().isEmpty());

    pad.setAxisMapString("");
    QVERIFY(pad.axisMapString().isEmpty());
}

void TestGamepad::overrideToMissingAxisFallsBackToDefault()
{
    Gamepad pad(static_cast<int>(mId));
    pad.setAxisMapString("0:99");
    setAxis(PhysLeftX, 9000);
    QCOMPARE(pad.axisLeftX(), 9000 / 32767.0);
}

void TestGamepad::detachIsReportedAsDisconnected()
{
    Gamepad pad(static_cast<int>(mId));
    QVERIFY(pad.isConnected());

    detachPad();
    // Preferences polls like this every 100 ms before checking isConnected().
    pad.update();
    pad.axisLeftX();

    QVERIFY(!pad.isConnected());
    QVERIFY(!Gamepad::connectedGamepads().contains(pad.deviceId()));
}

QTEST_GUILESS_MAIN(TestGamepad)
#include "tst_gamepad.moc"
