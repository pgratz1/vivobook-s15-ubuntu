# Out-of-tree build of hid-asus-ec (also used by DKMS through kbuild's M=)
obj-m += hid-asus-ec.o

KDIR ?= /lib/modules/$(shell uname -r)/build

all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules
clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) clean
