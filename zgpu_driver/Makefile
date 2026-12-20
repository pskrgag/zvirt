KDIR ?= /home/paskripkin/Documents/kernel_workspace/kernel_source/my_tree/build

all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) LLVM=1 modules

clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) clean

rust-analyzer:
	$(MAKE) -C $(KDIR) M=$(CURDIR) LLVM=1 rust-analyzer
