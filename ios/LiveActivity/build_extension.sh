#!/bin/sh
# Builds the VESCRideActivity widget extension and embeds it into the app
# bundle before Xcode signs the containing app. CMake equivalent of the
# QMAKE_POST_LINK step in ios/live_activity.pri.
#
# Runs as a post-build script phase of the app target in the Xcode project
# that CMake generates, so the app's Xcode build settings (CONFIGURATION,
# PLATFORM_NAME, ARCHS, PRODUCT_BUNDLE_IDENTIFIER, ...) are in the environment.

set -e

DIR="$(cd "$(dirname "$0")" && pwd)"

xcodebuild -quiet -project "$DIR/LiveActivity.xcodeproj" \
    -target VESCRideActivity -configuration "$CONFIGURATION" -sdk "$PLATFORM_NAME" \
    "ARCHS=$ARCHS" "VESC_APP_BUNDLE_ID=$PRODUCT_BUNDLE_IDENTIFIER" \
    "MARKETING_VERSION=$MARKETING_VERSION" "CURRENT_PROJECT_VERSION=$CURRENT_PROJECT_VERSION" \
    "DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM" "CODE_SIGN_IDENTITY=$CODE_SIGN_IDENTITY" \
    "CODE_SIGNING_ALLOWED=$CODE_SIGNING_ALLOWED" \
    "CONFIGURATION_BUILD_DIR=$BUILT_PRODUCTS_DIR/RideActivity" "OBJROOT=$OBJROOT/RideActivity" \
    build

mkdir -p "$TARGET_BUILD_DIR/$WRAPPER_NAME/PlugIns"
ditto "$BUILT_PRODUCTS_DIR/RideActivity/VESCRideActivity.appex" \
    "$TARGET_BUILD_DIR/$WRAPPER_NAME/PlugIns/VESCRideActivity.appex"
