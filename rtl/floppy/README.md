# Floppy

The SWIM II, the SuperDrive and the image chain, copied from [MacLCIII_MiSTer 25a01fc](https://github.com/meauxdal/MacLCIII_MiSTer/tree/25a01fc/rtl), where `lc475_swim2.v` is the same file. They come from the SE/30 and LC 475 cores.

Changed here: `floppy.v` gives the SWIM II its own clock enable. PrimeTime III feeds it 31.3344 MHz and the ROM sets the chip's divide-by-two bit, where Sonora feeds it 15.6672 MHz. The drive stays on 15.6672. Its read line passes a register on the way to the chip, for timing.
