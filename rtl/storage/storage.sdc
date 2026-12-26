# scsi_slow changes state on one clock in three (CE_DIV in f108_scsi.sv).
# Its sector buffer's platform port runs on every clock, but what reaches
# that port from inside changes only between transfers.
set_multicycle_path -setup 3 -from [get_registers {*|scsi_slow:*|*}] -to [get_registers {*|scsi_slow:*|*}]
set_multicycle_path -hold 2 -from [get_registers {*|scsi_slow:*|*}] -to [get_registers {*|scsi_slow:*|*}]
