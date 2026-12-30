SDKROOT := $(shell xcrun --sdk macosx --show-sdk-path)
export SDKROOT
ARCH := $(shell uname -m)
CXX := clang++
OPT ?= -Os
LTO ?= -flto=thin -fvisibility=hidden
FLAGS = -std=c++2b $(OPT) $(LTO) $(if $(DEBUG),-g) --embed-dir=$(B) -fobjc-arc -Wall -Wno-unused -Wno-misleading-indentation -Wno-dangling-else -Wno-c23-extensions -mmacosx-version-min=14.0
FW := -framework Foundation -framework AppKit -framework JavaScriptCore -framework CoreGraphics -framework CoreText -framework ImageIO -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework IOSurface -framework CoreImage -framework QuartzCore -framework Accelerate -framework UserNotifications -framework Security -framework CryptoKit -framework MediaToolbox -framework CoreAudio -L$(SDKROOT)/usr/lib/swift -lsqlite3 -lcompression -lz
CORE := base loop dom html css style layout text image svg paint net page tiles media mse meter js platform
B := build
OBJ := $(CORE:%=$(B)/%.o)
SWIFT_OBJ := $(B)/crypto.o
SIGN_SHELL := codesign -f -s - -o runtime --entitlements app/entitlements-shell.plist
SIGN := codesign -f -s - -o runtime --entitlements app/entitlements.plist
APP := Facet.app
all: $(B)/facet-shell app
app: $(APP)/Contents/MacOS/Facet
$(B)/%.o: src/%.cpp $(wildcard src/*.h) | $(B)
	$(CXX) $(FLAGS) -c $< -o $@
$(B)/%.o: src/%.mm $(wildcard src/*.h) | $(B)
	$(CXX) $(FLAGS) -c $< -o $@
$(B)/js.o: $(B)/scripts.z
$(B)/scripts.z: src/prelude.js src/platform.js | $(B)
	cat $^ | compression_tool -encode -a lzfse -o $@
$(B):
	mkdir -p $@
$(B)/crypto.o: src/crypto.swift | $(B)
	swiftc -O -parse-as-library -target $(ARCH)-apple-macosx14.0 -sdk $(SDKROOT) -c $< -o $@
$(B)/facet-shell: $(OBJ) $(SWIFT_OBJ) $(B)/shell.o app/entitlements-shell.plist
	$(CXX) $(LTO) $(OBJ) $(SWIFT_OBJ) $(B)/shell.o $(FW) -o $@ && $(SIGN_SHELL) $@ 2>/dev/null
$(B)/app.o: app/app.mm $(wildcard app/*.h src/*.h) | $(B)
	$(CXX) $(FLAGS) -c $< -o $@
$(B)/Facet.icns: app/icon.mm | $(B)
	$(CXX) -std=c++2b -fobjc-arc $< -framework AppKit -o $(B)/icon && mkdir -p $(B)/gem.iconset && rm -f $(B)/gem.iconset/*.png && $(B)/icon $(B)/gem.iconset && iconutil -c icns $(B)/gem.iconset -o $@
$(APP)/Contents/MacOS/Facet: $(OBJ) $(SWIFT_OBJ) $(B)/app.o app/Info.plist app/entitlements.plist $(B)/Facet.icns
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp app/Info.plist $(APP)/Contents/Info.plist && cp $(B)/Facet.icns $(APP)/Contents/Resources/
	$(CXX) $(LTO) $(OBJ) $(SWIFT_OBJ) $(B)/app.o $(FW) -framework UniformTypeIdentifiers -framework Carbon -framework Network -Wl,-dead_strip -Wl,-S -Wl,-x -o $@
	$(SIGN) $(APP)
clean:
	rm -rf build
.PHONY: all app clean
