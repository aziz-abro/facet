SDKROOT := $(shell xcrun --sdk macosx --show-sdk-path)
export SDKROOT
CXX := clang++
OPT ?= -Os
LTO ?= -flto=thin -fvisibility=hidden
FLAGS = -std=c++2b $(OPT) $(LTO) $(if $(DEBUG),-g) --embed-dir=$(B) -fobjc-arc -Wall -Wno-unused -Wno-misleading-indentation -Wno-dangling-else -Wno-c23-extensions -mmacosx-version-min=14.0
FW := -framework Foundation -framework AppKit -framework JavaScriptCore -framework CoreGraphics -framework CoreText -framework ImageIO -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework IOSurface -framework CoreImage -framework QuartzCore -framework Accelerate -framework UserNotifications -framework Security -framework MediaToolbox -framework CoreAudio -lsqlite3 -lcompression -lz
CORE := base loop dom html css style layout text image svg paint net page tiles media meter js platform
B := build
OBJ := $(CORE:%=$(B)/%.o)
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
$(B)/facet-shell: $(OBJ) $(B)/shell.o app/entitlements.plist
	$(CXX) $(LTO) $(OBJ) $(B)/shell.o $(FW) -o $@ && $(SIGN) $@ 2>/dev/null
$(B)/app.o: app/app.mm $(wildcard src/*.h) | $(B)
	$(CXX) $(FLAGS) -c $< -o $@
$(B)/Facet.icns: app/icon.mm | $(B)
	$(CXX) -std=c++2b -fobjc-arc $< -framework AppKit -o $(B)/icon && mkdir -p $(B)/gem.iconset && rm -f $(B)/gem.iconset/*.png && $(B)/icon $(B)/gem.iconset && iconutil -c icns $(B)/gem.iconset -o $@
$(APP)/Contents/MacOS/Facet: $(OBJ) $(B)/app.o app/Info.plist app/entitlements.plist $(B)/Facet.icns
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp app/Info.plist $(APP)/Contents/Info.plist && cp $(B)/Facet.icns $(APP)/Contents/Resources/
	$(CXX) $(LTO) $(OBJ) $(B)/app.o $(FW) -framework UniformTypeIdentifiers -framework Carbon -framework Network -Wl,-dead_strip -Wl,-S -Wl,-x -o $@
	$(SIGN) $(APP)
clean:
	rm -rf build
.PHONY: all app clean
