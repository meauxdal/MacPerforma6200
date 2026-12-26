# Parts from the LC 475

Copied from [MacLC475_MiSTer 473d7c7](https://github.com/meauxdal/MacLC475_MiSTer/tree/473d7c74501c8a66cbee29eabe0b746dd5b8eece/rtl): the VIA (Gideon Zweijtzer, GPL 3), the 8530 and the ADB devices (from the SE/30 core), the SWIM II, and Cuda's MCU. Changed here: `SIM_SKIP_HOLD` in `cuda/cuda_mcu.sv` speeds up Cuda's start in simulation, and the ADB devices' microsecond divider has 18 bits, because 16 stop working above 65.5 MHz (`rtl/host/cuda_pram_host.sv` had the same limit). Fix faults in these there as well.
