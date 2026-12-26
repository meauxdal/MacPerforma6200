# Parts from the LC 475

Copied from [MacLC475_MiSTer 473d7c7](https://github.com/meauxdal/MacLC475_MiSTer/tree/473d7c74501c8a66cbee29eabe0b746dd5b8eece/rtl): the VIA (Gideon Zweijtzer, GPL 3), the 8530 and the ADB devices (from the SE/30 core), the SWIM II, and Cuda's MCU. The only change here is in `cuda/cuda_mcu.sv`, where `SIM_SKIP_HOLD` speeds up Cuda's start in simulation. Fix faults in these there as well.
