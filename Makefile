CC = clang
ASFLAGS = -arch arm64
LDFLAGS = -nostdlib -lSystem -framework Cocoa -framework CoreGraphics -framework QuartzCore -framework AudioToolbox -Wl,-dead_strip,-S,-no_data_const

all: nes

nes: nes.s
	$(CC) $(ASFLAGS) $(LDFLAGS) nes.s -o nes
	strip -x nes
	codesign -f -s - nes
	@ls -lh nes
	@size -m nes

clean:
	rm -f nes *.o

.PHONY: all clean
