/**
 *    vanilla_core.v
 *
 *    Link to schematic:
 *    https://docs.google.com/presentation/d/1ZeRHYhqMHJQ0mRgDTilLuWQrZF7On-Be_KNNosgeW0c/edit?usp=sharing
 *
 */

`include "bsg_manycore_defines.svh"
`include "bsg_vanilla_defines.svh"

module vanilla_core
  import bsg_vanilla_pkg::*;
  import bsg_manycore_pkg::*;
  import bsg_manycore_addr_pkg::*;
  #(`BSG_INV_PARAM(data_width_p)
    , `BSG_INV_PARAM(dmem_size_p)
    
    , `BSG_INV_PARAM(icache_entries_p)
    , `BSG_INV_PARAM(icache_tag_width_p)

    , `BSG_INV_PARAM(x_cord_width_p)
    , `BSG_INV_PARAM(y_cord_width_p)

    , `BSG_INV_PARAM(pod_x_cord_width_p)
    , `BSG_INV_PARAM(pod_y_cord_width_p)
    , `BSG_INV_PARAM(barrier_dirs_p)

    , `BSG_INV_PARAM(icache_block_size_in_words_p)
   
    , localparam barrier_lg_dirs_lp=`BSG_SAFE_CLOG2(barrier_dirs_p+1)
    , parameter credit_counter_width_p=`BSG_WIDTH(32)

    // For network input FIFO credit counting
      // By default, 3 credits are needed, because the round trip to get the credit back takes three cycles.
      // ID->EXE->FIFO->CREDIT.
    , `BSG_INV_PARAM(fwd_fifo_els_p)
    , localparam lg_fwd_fifo_els_lp=`BSG_WIDTH(fwd_fifo_els_p)

    , dmem_addr_width_lp=`BSG_SAFE_CLOG2(dmem_size_p)
    , pc_width_lp=(icache_tag_width_p+`BSG_SAFE_CLOG2(icache_entries_p))
    , reg_addr_width_lp = RV32_reg_addr_width_gp
    , data_mask_width_lp=(data_width_p>>3)

    , parameter debug_p=0
  )
  (
    input clk_i
    // network_reset_i used in icache to reset the icache write counter 
    // so that icache can be written by remote packets while the tile is still in freeze reset.
    , input network_reset_i
    , input reset_i

    , input [pc_width_lp-1:0] pc_init_val_i

    // to network
    , output remote_req_s remote_req_o
    , output logic remote_req_v_o
    , input remote_req_credit_i

    // from network
    , input icache_v_i
    , input [pc_width_lp-1:0] icache_pc_i
    , input [data_width_p-1:0] icache_instr_i
    , output logic icache_yumi_o
    
    , input ifetch_v_i
    , input [data_width_p-1:0] ifetch_instr_i
  
    , input remote_dmem_v_i
    , input remote_dmem_w_i
    , input [dmem_addr_width_lp-1:0] remote_dmem_addr_i
    , input [data_mask_width_lp-1:0] remote_dmem_mask_i
    , input [data_width_p-1:0] remote_dmem_data_i
    , output logic [data_width_p-1:0] remote_dmem_data_o
    , output logic remote_dmem_yumi_o

    , input [reg_addr_width_lp-1:0] float_remote_load_resp_rd_i
    , input [data_width_p-1:0] float_remote_load_resp_data_i
    , input float_remote_load_resp_v_i
    , input float_remote_load_resp_force_i
    , output logic float_remote_load_resp_yumi_o

    , input [reg_addr_width_lp-1:0] int_remote_load_resp_rd_i
    , input [data_width_p-1:0] int_remote_load_resp_data_i
    , input int_remote_load_resp_v_i
    , input int_remote_load_resp_force_i
    , output logic int_remote_load_resp_yumi_o

    , input invalid_eva_access_i

    // remote interrupt interface
    , input remote_interrupt_set_i
    , input remote_interrupt_clear_i
    , output logic remote_interrupt_pending_bit_o

    // remaining credits
    , input [credit_counter_width_p-1:0] out_credits_used_i    

    // barrier interface
    , input barrier_data_i
    , output barrier_data_o
    , output [barrier_dirs_p-1:0] barrier_src_r_o
    , output [barrier_lg_dirs_lp-1:0] barrier_dest_r_o

    // pod csr coord.
    , output [pod_x_cord_width_p-1:0] cfg_pod_x_o
    , output [pod_y_cord_width_p-1:0] cfg_pod_y_o
   
    // For debugging + reset
    , input [x_cord_width_p-1:0] global_x_i
    , input [y_cord_width_p-1:0] global_y_i
  );



  // reset edge down detect
  logic reset_r;
  bsg_dff #(.width_p(1)) reset_dff (
    .clk_i(clk_i)
    ,.data_i(reset_i)
    ,.data_o(reset_r)
  );  

  wire reset_down = reset_r & ~reset_i;


  // pipeline signals
  // ctrl signals set to zero when reset_i is high.
  // data signals are not reset to zero.
  logic id_en, exe_en, mem_ctrl_en, mem_data_en,
        fp_exe_ctrl_en, fp_exe_data_en, flw_wb_ctrl_en, flw_wb_data_en;
  id_signals_s id_r, id_n;
  exe_signals_s exe_r, exe_n;
  mem_ctrl_signals_s mem_ctrl_r, mem_ctrl_n;
  mem_data_signals_s mem_data_r, mem_data_n;
  wb_ctrl_signals_s wb_ctrl_r, wb_ctrl_n;
  wb_data_signals_s wb_data_r, wb_data_n;
  fp_exe_ctrl_signals_s fp_exe_ctrl_n, fp_exe_ctrl_r;
  fp_exe_data_signals_s fp_exe_data_n, fp_exe_data_r;
  flw_wb_ctrl_signals_s flw_wb_ctrl_n, flw_wb_ctrl_r;
  flw_wb_data_signals_s flw_wb_data_n, flw_wb_data_r;

  // icache
  //
  localparam lg_icache_block_size_in_words_lp = `BSG_SAFE_CLOG2(icache_block_size_in_words_p);
  logic icache_v_li;
  logic icache_w_li;
  logic icache_read_pc_plus4_li;

  logic [pc_width_lp-1:0] icache_w_pc;
  logic [data_width_p-1:0] icache_winstr;

  logic [pc_width_lp-1:0] pc_n, pc_r;
  instruction_s instruction;
  instruction_s instruction_2;
  logic         instruction_2_valid;
  logic icache_miss;
  logic icache_flush;
  logic icache_flush_r_lo;
  logic icache_branch_predicted_taken_lo;

  logic [pc_width_lp-1:0] jalr_prediction; 
  logic [pc_width_lp-1:0] pred_or_jump_addr; 
 
 
  icache #(
    .icache_tag_width_p(icache_tag_width_p)
    ,.icache_entries_p(icache_entries_p)
    ,.icache_block_size_in_words_p(icache_block_size_in_words_p)
  ) icache0 (
    .clk_i(clk_i)
    ,.network_reset_i(network_reset_i)
    ,.reset_i(reset_i)
   
    ,.v_i(icache_v_li)
    ,.w_i(icache_w_li)
    ,.flush_i(icache_flush)
    ,.read_pc_plus4_i(icache_read_pc_plus4_li)

    ,.w_pc_i(icache_w_pc)
    ,.w_instr_i(icache_winstr)

    ,.pc_i(pc_n)
    ,.jalr_prediction_i(jalr_prediction)

    ,.instr_o(instruction)
    ,.instr_2_o(instruction_2)
    ,.instr_2_valid_o(instruction_2_valid)
    ,.pred_or_jump_addr_o(pred_or_jump_addr)
    ,.pc_r_o(pc_r)
    ,.icache_miss_o(icache_miss)
    ,.icache_flush_r_o(icache_flush_r_lo)
    ,.branch_predicted_taken_o(icache_branch_predicted_taken_lo)
  );

  wire [pc_width_lp-1:0] pc_plus4 = pc_r + 1'b1;

  // ifetch counter
  logic [lg_icache_block_size_in_words_lp-1:0] ifetch_count_r;
  always_ff @ (posedge clk_i) begin
    if (reset_i) begin
      ifetch_count_r <= '0;
    end
    else begin
      if (ifetch_v_i) begin
        ifetch_count_r <= ifetch_count_r + 1'b1;
      end
    end
  end

  // debug pc
  // synopsys translate_off
  wire [data_width_p-1:0] if_pc = {{(data_width_p-pc_width_lp-2){1'b0}}, pc_r, 2'b00};
  wire [data_width_p-1:0] id_pc = (id_r.pc_plus4 - 'd4);
  wire [data_width_p-1:0] exe_pc = (exe_r.pc_plus4 - 'd4);
  // synopsys translate_on

  // instruction decode
  //
  decode_s decode;
  fp_decode_s fp_decode;

  cl_decode decode0 (
    .instruction_i(instruction)
    ,.decode_o(decode)
    ,.fp_decode_o(fp_decode)
  ); 
  
  // === DUAL ISSUE: Second instruction decoder ===
  decode_s decode_2;
  fp_decode_s fp_decode_2;

  cl_decode decode1 (
    .instruction_i(instruction_2)
    ,.decode_o(decode_2)
    ,.fp_decode_o(fp_decode_2)
  );

  // === DUAL ISSUE: Pairing logic ===
  // Dual issue is allowed when:
  // 1. Second instruction is valid (fetched from icache)
  // 2. Exactly one instruction is INT and the other is FP
  // 3. No structural or data hazards between the pair
  wire instr1_is_fp = decode.is_fp_op;
  wire instr2_is_fp = decode_2.is_fp_op;

  // If instr1 is FP, swap so INT always goes to id_n, FP goes to fp_id_n
  wire swap_pair = instr1_is_fp;

  // Select which instruction goes to INT pipeline vs FP pipeline
  instruction_s int_instr_selected;
  decode_s      int_decode_selected;
  instruction_s fp_instr_selected;
  decode_s      fp_decode_full_selected;
  fp_decode_s   fp_fp_decode_selected;

  assign int_instr_selected       = swap_pair ? instruction_2 : instruction;
  assign int_decode_selected      = swap_pair ? decode_2      : decode;
  assign fp_instr_selected        = swap_pair ? instruction   : instruction_2;
  assign fp_decode_full_selected  = swap_pair ? decode         : decode_2;
  assign fp_fp_decode_selected    = swap_pair ? fp_decode      : fp_decode_2;

  // --- M3: Hazard detection for dual issue ---

  // Hazard 1: IMUL structural hazard
  // IMUL shares fpu_float hardware with FP instructions
  wire int_is_imul = int_decode_selected.is_imul_op;

  // Hazard 2: WAW on INT RF
  // Some FP instructions (fcvt.w.s, feq.s, etc.) write to INT RF
  // If both INT and FP write to the same INT register -> WAW hazard
  wire fp_writes_int_rf = (fp_fp_decode_selected.fpu_int_op != '0);
  wire [reg_addr_width_lp-1:0] int_rd = int_instr_selected.rd;
  wire [reg_addr_width_lp-1:0] fp_rd  = fp_instr_selected.rd;
  wire waw_hazard = fp_writes_int_rf 
                  & int_decode_selected.write_rd
                  & (int_rd == fp_rd) 
                  & (int_rd != '0);

  // Hazard 3: RAW from INT to FP
  // FP instruction reads INT RF (e.g. fcvt.s.w reads rs1 from INT RF)
  // If INT instruction writes to a register that FP reads -> RAW hazard
  wire fp_reads_int_rs1 = fp_decode_full_selected.read_rs1 & ~fp_decode_full_selected.read_frs1;
  wire [reg_addr_width_lp-1:0] fp_rs1 = fp_instr_selected.rs1;
  wire raw_int_to_fp = fp_reads_int_rs1 
                     & int_decode_selected.write_rd 
                     & (fp_rs1 == int_rd) 
                     & (int_rd != '0);

  // Hazard 4: Float RAW and WAW between INT and FP for parallel pairing
  wire int_writes_frd = int_decode_selected.write_frd;
  wire [reg_addr_width_lp-1:0] int_frd = int_instr_selected.rd;

  wire fp_reads_frs1 = fp_decode_full_selected.read_frs1;
  wire fp_reads_frs2 = fp_decode_full_selected.read_frs2;
  wire fp_reads_frs3 = fp_decode_full_selected.read_frs3;
  wire [reg_addr_width_lp-1:0] fp_frs2 = fp_instr_selected.rs2;
  wire [reg_addr_width_lp-1:0] fp_frs3 = fp_instr_selected[31:27];

  wire raw_float_int_to_fp = int_writes_frd & (
      (fp_reads_frs1 & (int_frd == fp_rs1)) |
      (fp_reads_frs2 & (int_frd == fp_frs2)) |
      (fp_reads_frs3 & (int_frd == fp_frs3))
  );

  wire fp_writes_frd = fp_decode_full_selected.write_frd;
  wire [reg_addr_width_lp-1:0] fp_frd = fp_instr_selected.rd;
  
  wire int_reads_frs1 = int_decode_selected.read_frs1;
  wire int_reads_frs2 = int_decode_selected.read_frs2;
  wire int_reads_frs3 = int_decode_selected.read_frs3;
  wire [reg_addr_width_lp-1:0] int_frs1 = int_instr_selected.rs1;
  wire [reg_addr_width_lp-1:0] int_frs2 = int_instr_selected.rs2;
  wire [reg_addr_width_lp-1:0] int_frs3 = int_instr_selected[31:27];

  wire raw_float_fp_to_int = fp_writes_frd & (
      (int_reads_frs1 & (fp_frd == int_frs1)) |
      (int_reads_frs2 & (fp_frd == int_frs2)) |
      (int_reads_frs3 & (fp_frd == int_frs3))
  );
  
  wire waw_float_hazard = int_writes_frd & fp_writes_frd & (int_frd == fp_frd);

  // Hazard 5: Float Scoreboard Structural Hazard
  // The stall_depend_long_op float scoreboard only has ONE score port.
  // If `flw` (INT pipeline) and `fdiv/fsqrt` (FP pipeline) dual issue, they will both
  // attempt to score their destination registers in the EXE stage at the exact same time.
  // The float_sb_score_id mux defaults to fdiv's rd, causing flw to silently drop its 
  // lock, leading to garbage data reads for dependent instructions.
  wire int_scores_fsb = int_decode_selected.is_load_op & int_decode_selected.write_frd;
  wire fp_scores_fsb = fp_fp_decode_selected.is_fdiv_op | fp_fp_decode_selected.is_fsqrt_op;
  wire fsb_score_hazard = int_scores_fsb & fp_scores_fsb;

  // Hazard 6: Scoreboard Read Port Structural Hazard
  // The float scoreboard only has 3 read ports (used by fp_id_r). If id_r (like fsw)
  // reads a float register, it bypasses the scoreboard logic entirely during dual issue.
  wire id_reads_float_reg = int_decode_selected.read_frs1 | int_decode_selected.read_frs2 | int_decode_selected.read_frs3;
  wire fp_reads_int_reg = fp_decode_full_selected.read_rs1 | fp_decode_full_selected.read_rs2;

  // Hazard 7: Control Flow and Complex Structural Hazards
  // If either instruction is a branch, jump, AMO, Load-Reserved, Store-Conditional,
  // CSR op, or Fence, we MUST NOT dual-issue it to ensure hardware consistency.
  wire instr1_is_control = decode.is_branch_op | decode.is_jal_op | decode.is_jalr_op;
  wire instr2_is_control = decode_2.is_branch_op | decode_2.is_jal_op | decode_2.is_jalr_op;

  wire instr1_is_complex = decode.is_amo_op | decode.is_lr_op | decode.is_lr_aq_op | decode.is_csr_op | decode.is_fence_op | decode.is_barsend_op | decode.is_barrecv_op;
  wire instr2_is_complex = decode_2.is_amo_op | decode_2.is_lr_op | decode_2.is_lr_aq_op | decode_2.is_csr_op | decode_2.is_fence_op | decode_2.is_barsend_op | decode_2.is_barrecv_op;

  // Hazard 8: RAW from FP to INT (Integer Registers)
  // FP instruction writes to INT RF (e.g. flt.s writes to integer rd)
  // If younger INT instruction reads this integer register -> RAW hazard
  wire int_reads_rs1 = int_decode_selected.read_rs1;
  wire int_reads_rs2 = int_decode_selected.read_rs2;
  wire fp_writes_int_rd = fp_decode_full_selected.write_rd;
  wire raw_int_fp_to_int = fp_writes_int_rd & (
      (int_reads_rs1 & (fp_rd == int_instr_selected.rs1)) |
      (int_reads_rs2 & (fp_rd == int_instr_selected.rs2))
  ) & (fp_rd != '0);

  // Final dual issue decision
  // FLW + FPU float pairing is allowed: dual-write-port FP RF handles concurrent writeback
  wire can_dual_issue = instruction_2_valid
                      & (instr1_is_fp ^ instr2_is_fp)
                      & ~int_is_imul
                      & ~waw_hazard
                      & ~raw_int_to_fp
                      & ~raw_float_int_to_fp
                      & ~raw_float_fp_to_int
                      & ~raw_int_fp_to_int
                      & ~waw_float_hazard
                      & ~fsb_score_hazard
                      & ~id_reads_float_reg
                      & ~fp_reads_int_reg
                      & ~instr1_is_control
                      & ~instr2_is_control
                      & ~instr1_is_complex
                      & ~instr2_is_complex;
  
  
  

  //////////////////////////////
  //                          //
  //        ID STAGE          //
  //                          //
  //////////////////////////////

  bsg_dff_reset_en #(
    .width_p($bits(id_signals_s))
  ) id_pipeline (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.en_i(id_en)
    ,.data_i(id_n)
    ,.data_o(id_r)
  );

  // === DUAL ISSUE: FP instruction pipeline register ===
  id_signals_s fp_id_n, fp_id_r;
  logic fp_id_en;
  logic dual_issue_n, dual_issue_r;

  bsg_dff_reset_en #(
    .width_p($bits(id_signals_s))
  ) fp_id_pipeline (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.en_i(fp_id_en)
    ,.data_i(fp_id_n)
    ,.data_o(fp_id_r)
  );

  bsg_dff_reset_en #(
    .width_p(1)
  ) dual_issue_dff (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.en_i(id_en)
    ,.data_i(dual_issue_n)
    ,.data_o(dual_issue_r)
  );
  
  
  // int regfile
  //
  logic int_rf_wen;
  logic [reg_addr_width_lp-1:0] int_rf_waddr;
  logic [data_width_p-1:0] int_rf_wdata;
 
  logic [1:0] int_rf_read;
  logic [1:0][data_width_p-1:0] int_rf_rdata;

  regfile #(
    .width_p(data_width_p)
    ,.els_p(RV32_reg_els_gp)
    ,.num_rs_p(2)
    ,.x0_tied_to_zero_p(1)
  ) int_rf (
    .clk_i(clk_i)
    ,.reset_i(reset_i)

    ,.w_v_i(int_rf_wen)
    ,.w_addr_i(int_rf_waddr)
    ,.w_data_i(int_rf_wdata)

    ,.r_v_i(int_rf_read)
    ,.r_addr_i({id_n.instruction.rs2, id_n.instruction.rs1})
    ,.r_data_o(int_rf_rdata)
  );
  

  //  int scoreboard
  //
  logic int_dependency;
  logic int_sb_score;
  logic [reg_addr_width_lp-1:0] int_sb_score_id;
  logic int_sb_clear;
  logic [reg_addr_width_lp-1:0] int_sb_clear_id;

  scoreboard #(
    .els_p(RV32_reg_els_gp)
    ,.num_src_port_p(2)
    ,.num_clear_port_p(1)
    ,.x0_tied_to_zero_p(1)
  ) int_sb (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
  
    ,.src_id_i({id_r.instruction.rs2, id_r.instruction.rs1})
    ,.dest_id_i(id_r.instruction.rd)

    ,.op_reads_rf_i({id_r.decode.read_rs2, id_r.decode.read_rs1})
    ,.op_writes_rf_i(id_r.decode.write_rd)

    ,.score_i(int_sb_score)
    ,.score_id_i(int_sb_score_id)

    ,.clear_i(int_sb_clear)
    ,.clear_id_i(int_sb_clear_id)

    ,.dependency_o(int_dependency)
  );


  // FP regfile
  //
  logic float_rf_wen;
  logic [reg_addr_width_lp-1:0] float_rf_waddr;
  logic [fpu_recoded_data_width_gp-1:0] float_rf_wdata;

  logic float_rf_wen_b;
  logic [reg_addr_width_lp-1:0] float_rf_waddr_b;
  logic [fpu_recoded_data_width_gp-1:0] float_rf_wdata_b;
 
  logic [2:0] float_rf_read;
  logic [2:0][fpu_recoded_data_width_gp-1:0] float_rf_rdata;

  // FP RF read address: use FP instruction's fields when dual issuing
  wire [reg_addr_width_lp-1:0] fp_rf_rs1_addr = can_dual_issue 
      ? fp_instr_selected.rs1 : instruction.rs1;
  wire [reg_addr_width_lp-1:0] fp_rf_rs2_addr = can_dual_issue 
      ? fp_instr_selected.rs2 : instruction.rs2;
  wire [4:0] fp_rf_rs3_addr = can_dual_issue 
      ? fp_instr_selected[31:27] : instruction[31:27];
  

  // Dual-write-port FP register file (Port A primary, Port B for FLW+FPU concurrent WB)
  // Port A wins on same-address conflict (last assignment in always_ff)
  logic [fpu_recoded_data_width_gp-1:0] float_rf_mem [0:RV32_reg_els_gp-1];

  always_ff @(posedge clk_i) begin
    if (float_rf_wen_b)
      float_rf_mem[float_rf_waddr_b] <= float_rf_wdata_b;
    if (float_rf_wen)
      float_rf_mem[float_rf_waddr] <= float_rf_wdata;
  end

  // Registered read addresses (matching original regfile_synth behavior).
  // The address is latched when float_rf_read[i] is asserted, so the read
  // data aligns with the ID stage, not the IF stage.
  logic [reg_addr_width_lp-1:0] fp_rf_rs1_addr_r, fp_rf_rs2_addr_r;
  logic [4:0] fp_rf_rs3_addr_r;

  always_ff @(posedge clk_i) begin
    if (float_rf_read[0]) fp_rf_rs1_addr_r <= fp_rf_rs1_addr;
    if (float_rf_read[1]) fp_rf_rs2_addr_r <= fp_rf_rs2_addr;
    if (float_rf_read[2]) fp_rf_rs3_addr_r <= fp_rf_rs3_addr;
  end

  assign float_rf_rdata[0] = float_rf_mem[fp_rf_rs1_addr_r];
  assign float_rf_rdata[1] = float_rf_mem[fp_rf_rs2_addr_r];
  assign float_rf_rdata[2] = float_rf_mem[fp_rf_rs3_addr_r];

  // synopsys translate_off
  always_ff @(negedge clk_i) begin
    if (~reset_i & float_rf_wen & float_rf_wen_b & (float_rf_waddr == float_rf_waddr_b))
      $warning("FP RF dual write to same address f%0d at time %0t", float_rf_waddr, $time);
  end
  // synopsys translate_on


  // FP scoreboard
  //
  // M4: Mux scoreboard inputs for dual issue
  wire [reg_addr_width_lp-1:0] fp_sb_rs1 = dual_issue_r ? fp_id_r.instruction.rs1 : id_r.instruction.rs1;
  wire [reg_addr_width_lp-1:0] fp_sb_rs2 = dual_issue_r ? fp_id_r.instruction.rs2 : id_r.instruction.rs2;
  wire [4:0] fp_sb_rs3 = dual_issue_r ? fp_id_r.instruction[31:27] : id_r.instruction[31:27];
  wire [reg_addr_width_lp-1:0] fp_sb_rd = dual_issue_r ? fp_id_r.instruction.rd : id_r.instruction.rd;
  wire fp_sb_read_frs1 = dual_issue_r ? fp_id_r.decode.read_frs1 : id_r.decode.read_frs1;
  wire fp_sb_read_frs2 = dual_issue_r ? fp_id_r.decode.read_frs2 : id_r.decode.read_frs2;
  wire fp_sb_read_frs3 = dual_issue_r ? fp_id_r.decode.read_frs3 : id_r.decode.read_frs3;
  wire fp_sb_write_frd = dual_issue_r ? fp_id_r.decode.write_frd : id_r.decode.write_frd;

  logic float_dependency;
  logic float_sb_score;
  logic [reg_addr_width_lp-1:0] float_sb_score_id;
  logic float_sb_clear;
  logic [reg_addr_width_lp-1:0] float_sb_clear_id;

  scoreboard #(
    .els_p(RV32_reg_els_gp)
    ,.x0_tied_to_zero_p(0)
    ,.num_src_port_p(3)
    ,.num_clear_port_p(1)
  ) float_sb (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
  
    ,.src_id_i({fp_sb_rs3, fp_sb_rs2, fp_sb_rs1})
    ,.dest_id_i(fp_sb_rd)

    ,.op_reads_rf_i({fp_sb_read_frs3, fp_sb_read_frs2, fp_sb_read_frs1})
    ,.op_writes_rf_i(fp_sb_write_frd)

    ,.score_i(float_sb_score)
    ,.score_id_i(float_sb_score_id)

    ,.clear_i(float_sb_clear)
    ,.clear_id_i(float_sb_clear_id)

    ,.dependency_o(float_dependency)
  );

  // FCSR
  //
  logic fcsr_v_li;
  logic [2:0] fcsr_funct3_li;
  logic [reg_addr_width_lp-1:0] fcsr_rs1_li;
  fcsr_s fcsr_data_li;
  logic [11:0] fcsr_addr_li;
  fcsr_s fcsr_data_lo;
  logic fcsr_data_v_lo;
  logic [1:0] fcsr_fflags_v_li;
  fflags_s [1:0] fcsr_fflags_li;
  frm_e frm_r;

  fcsr fcsr0 (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    
    ,.v_i(fcsr_v_li)
    ,.funct3_i(fcsr_funct3_li)
    ,.rs1_i(fcsr_rs1_li)
    ,.data_i(fcsr_data_li)
    ,.addr_i(fcsr_addr_li)
    ,.data_o(fcsr_data_lo)
    ,.data_v_o(fcsr_data_v_lo)
    // [0] fpu_int -> MEM
    // [1] fpu_float, fdiv -> FP_WB
    ,.fflags_v_i(fcsr_fflags_v_li)
    ,.fflags_i(fcsr_fflags_li)
    ,.frm_o(frm_r)
  );

  
  // MCSR
  logic mcsr_we_li;
  logic [data_width_p-1:0] mcsr_data_li;
  logic [data_width_p-1:0] mcsr_data_lo;

  logic mcsr_instr_executed_li;
  logic mcsr_interrupt_entered_li;
  logic mcsr_mret_called_li;
  logic [pc_width_lp-1:0] mcsr_npc_r_li;

  csr_mstatus_s mstatus_r;
  csr_interrupt_vector_s mip_r;
  csr_interrupt_vector_s mie_r;
  logic [pc_width_lp-1:0] mepc_r;
  logic [credit_counter_width_p-1:0] credit_limit_r;
   
  logic mcsr_barsend_li;

  mcsr #(
    .pc_width_p(pc_width_lp)
    ,.credit_counter_width_p(credit_counter_width_p)
    ,.cfg_pod_width_p(pod_y_cord_width_p+pod_x_cord_width_p)
    ,.barrier_dirs_p(barrier_dirs_p)
  ) mcsr0 (
    .clk_i(clk_i)
    ,.reset_i(reset_i)

    ,.remote_interrupt_set_i(remote_interrupt_set_i)
    ,.remote_interrupt_clear_i(remote_interrupt_clear_i)

    ,.we_i      (mcsr_we_li)
    ,.addr_i    (id_r.instruction[31:20])
    ,.funct3_i  (id_r.instruction.funct3)
    ,.data_i    (mcsr_data_li)
    ,.rs1_i     (id_r.instruction.rs1)
    ,.data_o    (mcsr_data_lo)

    ,.cfg_pod_reset_val_i({global_y_i[y_cord_width_p-1-:pod_y_cord_width_p]
			   ,global_x_i[x_cord_width_p-1-:pod_x_cord_width_p]}
			  )
    ,.cfg_pod_r_o({cfg_pod_y_o,cfg_pod_x_o})
    ,.instr_executed_i(mcsr_instr_executed_li)
    ,.interrupt_entered_i(mcsr_interrupt_entered_li)
    ,.mret_called_i(mcsr_mret_called_li)
    ,.npc_r_i(mcsr_npc_r_li)

    ,.barsend_i(mcsr_barsend_li)
    ,.barrier_data_i(barrier_data_i)
    ,.barrier_data_o(barrier_data_o)

    ,.mstatus_r_o(mstatus_r)
    ,.mip_r_o(mip_r)
    ,.mie_r_o(mie_r)
    ,.mepc_r_o(mepc_r)
    ,.credit_limit_o(credit_limit_r)
    ,.barrier_src_r_o(barrier_src_r_o)
    ,.barrier_dest_r_o(barrier_dest_r_o)
  );

  // Sensitivity list like this is disliked by Verilator 4.213
  `ifndef VERILATOR
   always @ (cfg_pod_y_o or cfg_pod_x_o)
     begin
	$display("%m cfg_pod_r changing to y=%b x=%b"
		 , cfg_pod_y_o
		 , cfg_pod_x_o);
     end
  `endif
   
  // synopsys translate_off
  wire [pc_width_lp+2-1:0] mepc_00 = {mepc_r, 2'b00};
  // synopsys translate_on

  assign remote_interrupt_pending_bit_o = mip_r.remote; // make it accessible by remote packet.

  // Interrupt can be taken when mstatus.mie=1 and enable and pending bits are both on for an interrupt source,
  // When icache miss is not already in progress (e.g. no icache bubble in EXE, MEM or WB)
  wire remote_interrupt_ready = mip_r.remote & mie_r.remote;
  wire trace_interrupt_ready = mip_r.trace & mie_r.trace;
  wire interrupt_ready = mstatus_r.mie
                       & (remote_interrupt_ready | trace_interrupt_ready)
                       & ~(exe_r.icache_miss | mem_ctrl_r.icache_miss | wb_ctrl_r.icache_miss);



  // calculate mem address offset
  //
  wire [RV32_Iimm_width_gp-1:0] mem_addr_op2 = id_r.decode.is_store_op
    ? `RV32_Simm_12extract(id_r.instruction)
    : (id_r.decode.is_load_op
      ? `RV32_Iimm_12extract(id_r.instruction)
      : '0);

  // 'aq' register
  // When amo_op with aq is issued to EXE, 'aq' register is set.
  // While 'aq' is set, subsequent memory ops (e.g. load, store, lr, AMO) cannot be isssued, until 'aq' is cleared.
  // When the amoswap result returns and clears the scoreboard, it also clears the 'aq'.
  // Even if amoswap.w.aq has x0 as rd, 'aq' bit is set.
  // Since AMO op is only supported for remote, only remote resp can clear the 'aq'.
  logic aq_r;
  logic aq_clear;
  logic aq_set;
  logic [reg_addr_width_lp-1:0] aq_rd_r;

  always_ff @ (posedge clk_i) begin
    if (reset_i) begin
      aq_r <= 1'b0;
      aq_rd_r <= '0;
    end
    else begin
      if (aq_set) begin
        aq_r <= 1'b1;
        aq_rd_r <= id_r.instruction.rd;
      end
      else if (aq_clear) begin
        aq_r <= 1'b0;
      end
    end
  end


  // FP_EXE forwarding muxes
  //
  
  // select between rs1 and frs1
  logic [fpu_recoded_data_width_gp-1:0] frs1_select_val;
  logic select_rs1_to_fp_exe;

  bsg_mux #(
    .els_p(2)
    ,.width_p(fpu_recoded_data_width_gp)
  ) frs1_select_mux (
    .data_i({{1'b0, int_rf_rdata[0]}, float_rf_rdata[0]})
    ,.sel_i(select_rs1_to_fp_exe)
    ,.data_o(frs1_select_val)
  );
  
  logic frs1_forward_v;
  logic frs2_forward_v;
  logic frs3_forward_v;
  logic [fpu_recoded_data_width_gp-1:0] frs1_to_fp_exe;
  logic [fpu_recoded_data_width_gp-1:0] frs2_to_fp_exe;
  logic [fpu_recoded_data_width_gp-1:0] frs3_to_fp_exe;

  // Forwarding data: selects between Port A and Port B write data
  logic [fpu_recoded_data_width_gp-1:0] frs1_fwd_data;
  logic [fpu_recoded_data_width_gp-1:0] frs2_fwd_data;
  logic [fpu_recoded_data_width_gp-1:0] frs3_fwd_data;

  bsg_mux #(
    .els_p(2)
    ,.width_p(fpu_recoded_data_width_gp)
  ) frs1_fwd_mux (
    .data_i({frs1_fwd_data, frs1_select_val})
    ,.sel_i(frs1_forward_v)
    ,.data_o(frs1_to_fp_exe)
  );

  bsg_mux #(
    .els_p(2)
    ,.width_p(fpu_recoded_data_width_gp)
  ) frs2_fwd_mux (
    .data_i({frs2_fwd_data, float_rf_rdata[1]})
    ,.sel_i(frs2_forward_v)
    ,.data_o(frs2_to_fp_exe)
  );

  bsg_mux #(
    .els_p(2)
    ,.width_p(fpu_recoded_data_width_gp)
  ) frs3_fwd_mux (
    .data_i({frs3_fwd_data, float_rf_rdata[2]})
    ,.sel_i(frs3_forward_v)
    ,.data_o(frs3_to_fp_exe)
  );


  // EXE FORWARDING MUX
  logic [data_width_p-1:0] fsw_data;
  recFNToFN #(
    .expWidth(fpu_recoded_exp_width_gp)
    ,.sigWidth(fpu_recoded_sig_width_gp) 
  ) frs2_to_fn (
    .in(float_rf_rdata[1])
    ,.out(fsw_data)
  );

  logic [data_width_p-1:0] exe_result;
  logic [data_width_p-1:0] mem_result;
  logic [1:0] rs1_forward_sel;
  logic [1:0] rs2_forward_sel;
  logic [data_width_p-1:0] rs1_forward_val;
  logic [data_width_p-1:0] rs2_forward_val;
  logic rs1_forward_v;
  logic rs2_forward_v;

  bsg_mux #(
    .els_p(3)
    ,.width_p(data_width_p)
  ) exe_rs1_fwd_mux (
    .data_i({wb_data_r.rf_data, mem_result, exe_result})
    ,.sel_i(rs1_forward_sel)
    ,.data_o(rs1_forward_val)
  );
  
  bsg_mux #(
    .els_p(3)
    ,.width_p(data_width_p)
  ) exe_rs2_fwd_mux (
    .data_i({wb_data_r.rf_data, mem_result, exe_result})
    ,.sel_i(rs2_forward_sel)
    ,.data_o(rs2_forward_val)
  );

  logic [data_width_p-1:0] rs1_val_to_exe;
  logic [data_width_p-1:0] rs2_val_to_exe;

  assign rs1_val_to_exe = rs1_forward_v
    ? rs1_forward_val
    : int_rf_rdata[0];
  
  assign rs2_val_to_exe = id_r.decode.read_frs2
    ? fsw_data
    : (rs2_forward_v
      ? rs2_forward_val
      : int_rf_rdata[1]);


  //////////////////////////////
  //                          //
  //        EXE STAGE         //
  //                          //
  //////////////////////////////

  bsg_dff_reset_en #(
    .width_p($bits(exe_signals_s))
  ) exe_pipeline (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.en_i(exe_en)
    ,.data_i(exe_n)
    ,.data_o(exe_r)
  );



  // ALU
  //
  logic [data_width_p-1:0] alu_result;
  logic [pc_width_lp-1:0] alu_jalr_addr;
  logic alu_jump_now;

  alu #(
    .pc_width_p(pc_width_lp)
  ) alu0 (
    .rs1_i(exe_r.rs1_val)
    ,.rs2_i(exe_r.rs2_val)
    ,.pc_plus4_i(exe_r.pc_plus4)
    ,.op_i(exe_r.instruction)
    ,.result_o(alu_result)
    ,.jalr_addr_o(alu_jalr_addr)
    ,.jump_now_o(alu_jump_now)
  );



  // save pc+4 of jalr/jal for predicting jalr branch target
  // For risc-v, hints for saving return address for jalr/jal are encoded implicitly in the rd used.
  // For jalr/jal, save the pc+4 when rd = x1 or x5.
  wire jalr_prediction_write_en = (exe_r.decode.is_jal_op | exe_r.decode.is_jalr_op)
    & ((exe_r.instruction.rd == 5'd1) | (exe_r.instruction.rd == 5'd5));

  bsg_dff_reset_en_bypass #(
    .width_p(pc_width_lp)
  ) jalr_pred_dff (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.en_i(jalr_prediction_write_en)
    ,.data_i(exe_r.pc_plus4[2+:pc_width_lp])
    ,.data_o(jalr_prediction)
  ); 

  // alu/csr result mux
  wire [data_width_p-1:0] alu_or_csr_result = exe_r.decode.is_csr_op
    ? exe_r.rs2_val
    : alu_result;


  // IDIV
  //
  logic idiv_v_li;
  logic idiv_ready_and_lo;
  logic idiv_v_lo;
  logic [reg_addr_width_lp-1:0] idiv_rd_lo;
  logic [data_width_p-1:0] idiv_result_lo;
  logic idiv_yumi_li;

  idiv idiv0 (
    .clk_i(clk_i)
    ,.reset_i(reset_i)

    ,.v_i(idiv_v_li)
    ,.rs1_i(exe_r.rs1_val)
    ,.rs2_i(exe_r.rs2_val)
    ,.rd_i(exe_r.instruction.rd)
    ,.op_i(exe_r.decode.idiv_op)
    ,.ready_and_o(idiv_ready_and_lo)
  
    ,.v_o(idiv_v_lo)
    ,.rd_o(idiv_rd_lo)
    ,.result_o(idiv_result_lo)
    ,.yumi_i(idiv_yumi_li)
  );
  

  // LSU
  //
  logic lsu_remote_req_v_lo;
  logic lsu_dmem_v_lo;
  logic lsu_dmem_w_lo;
  logic [dmem_addr_width_lp-1:0] lsu_dmem_addr_lo;
  logic [data_width_p-1:0] lsu_dmem_data_lo;
  logic [data_mask_width_lp-1:0] lsu_dmem_mask_lo;
  logic lsu_reserve_lo;
  logic [1:0] lsu_byte_sel_lo;

  lsu #(
    .data_width_p(data_width_p)
    ,.pc_width_p(pc_width_lp)
    ,.dmem_size_p(dmem_size_p)
  ) lsu0 (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.exe_decode_i(exe_r.decode)
    ,.exe_rs1_i(exe_r.rs1_val)
    ,.exe_rs2_i(exe_r.rs2_val)
    ,.exe_rd_i(exe_r.instruction.rd)
    ,.mem_offset_i(exe_r.mem_addr_op2)
    ,.pc_plus4_i(exe_r.pc_plus4)
    ,.icache_miss_i(exe_r.icache_miss)

    ,.remote_req_o(remote_req_o)
    ,.remote_req_v_o(lsu_remote_req_v_lo)

    ,.dmem_v_o(lsu_dmem_v_lo)
    ,.dmem_w_o(lsu_dmem_w_lo)
    ,.dmem_addr_o(lsu_dmem_addr_lo)
    ,.dmem_data_o(lsu_dmem_data_lo)
    ,.dmem_mask_o(lsu_dmem_mask_lo)

    ,.reserve_o(lsu_reserve_lo)

    ,.byte_sel_o(lsu_byte_sel_lo)
  );


  // npc_r ('true next pc')
  // this keeps track of what should be the next PC of the instruction that was last in EXE (i.e. latest committed instruction).
  // this is updated when a valid instruction moves out of EXE (or FP_EXE)
  // For non-control instructions, this is pc+4.
  // For control instructions, this is the branch/jump target. 
  // This is used for setting mepc_r, when the interrupt is taken.
  // this is different from pc_n in IF, which could have mispredicted pc.
  logic npc_write_en;
  logic [pc_width_lp-1:0] npc_n, npc_r; 

  bsg_dff_en_bypass #(
    .width_p(pc_width_lp)
  ) npc_dff (
    .clk_i(clk_i)
    ,.en_i(npc_write_en)
    ,.data_i(npc_n)
    ,.data_o(npc_r)
  );


  // synopsys translate_off
  wire [pc_width_lp+2-1:0] npc_00 = {npc_r, 2'b00}; // for debugging
  // synopsys translate_on


  // 0 = forward branch (always predict 'not taken')
  // 1 = backward branch (always predict 'taken')
  // 'branch underpredict' means that branch was predicted to be "not taken", but actually needs to be taken.
  // 'branch overpredict' means that branch was predicted to be "taken", but actually needs to be not taken.
  // In either cases, the frontend should be flushed. 
  wire branch_under_predict = (alu_jump_now & ~exe_r.branch_predicted_taken);
  wire branch_over_predict  = (~alu_jump_now & exe_r.branch_predicted_taken); 
  wire branch_mispredict = (branch_under_predict | branch_over_predict) & exe_r.decode.is_branch_op;
  wire jalr_mispredict = exe_r.decode.is_jalr_op & (alu_jalr_addr != exe_r.pred_or_jump_addr[2+:pc_width_lp]);

  always_comb begin
    if (exe_r.decode.is_jalr_op) begin
      npc_n = alu_jalr_addr;
    end
    else if (exe_r.decode.is_mret_op) begin
      npc_n = mepc_r;
    end
    else if (exe_r.decode.is_jal_op | (exe_r.decode.is_branch_op & alu_jump_now)) begin
      npc_n = exe_r.pred_or_jump_addr[2+:pc_width_lp];
    end
    else begin
      npc_n = exe_r.pc_plus4[2+:pc_width_lp];
    end
  end




  //////////////////////////////
  //                          //
  //      FP EXE STAGE        //
  //                          //
  //////////////////////////////

  bsg_dff_reset_en #(
    .width_p($bits(fp_exe_ctrl_signals_s))
  ) fp_exe_ctrl_pipeline (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.en_i(fp_exe_ctrl_en)
    ,.data_i(fp_exe_ctrl_n)
    ,.data_o(fp_exe_ctrl_r)
  );

  bsg_dff_en #(
    .width_p($bits(fp_exe_data_signals_s))
  ) fp_exe_data_pipeline (
    .clk_i(clk_i)
    ,.en_i(fp_exe_data_en)
    ,.data_i(fp_exe_data_n)
    ,.data_o(fp_exe_data_r)
  );

  // FPU FLOAT
  //
  logic stall_fpu1_li;
  logic stall_fpu2_li;

  logic imul_v_lo;
  logic [data_width_p-1:0] imul_result_lo;
  logic [reg_addr_width_lp-1:0] imul_rd_lo;

  logic fpu_float_v_lo;
  logic [fpu_recoded_data_width_gp-1:0] fpu_float_result_lo;
  fflags_s fpu_float_fflags_lo;
  logic [reg_addr_width_lp-1:0] fpu_float_rd_lo;

  logic fpu1_v_r;
  logic [reg_addr_width_lp-1:0] fpu1_rd_r;

  fpu_float fpu_float0 (
    .clk_i(clk_i)
    ,.reset_i(reset_i)

    ,.stall_fpu1_i(stall_fpu1_li)
    ,.stall_fpu2_i(stall_fpu2_li)

    ,.imul_v_i(exe_r.decode.is_imul_op)
    ,.imul_rs1_i(exe_r.rs1_val)
    ,.imul_rs2_i(exe_r.rs2_val)
    ,.imul_rd_i(exe_r.instruction.rd)

    ,.fp_v_i(fp_exe_ctrl_r.fp_decode.is_fpu_float_op)
    ,.fpu_float_op_i(fp_exe_ctrl_r.fp_decode.fpu_float_op)
    ,.fp_rs1_i(fp_exe_data_r.rs1_val)
    ,.fp_rs2_i(fp_exe_data_r.rs2_val)
    ,.fp_rs3_i(fp_exe_data_r.rs3_val)
    ,.fp_rd_i(fp_exe_ctrl_r.rd)
    ,.fp_rm_i(fp_exe_ctrl_r.rm)

    ,.imul_v_o(imul_v_lo)
    ,.imul_result_o(imul_result_lo)
    ,.imul_rd_o(imul_rd_lo)

    ,.fp_v_o(fpu_float_v_lo)
    ,.fp_result_o(fpu_float_result_lo)
    ,.fp_fflags_o(fpu_float_fflags_lo)
    ,.fp_rd_o(fpu_float_rd_lo)
  
    ,.fpu1_v_r_o(fpu1_v_r)
    ,.fpu1_rd_o(fpu1_rd_r)
  );
 
  // FPU INT - computes float op that writes back to INT regfile. 
  logic [data_width_p-1:0] fpu_int_result_lo;
  fflags_s fpu_int_fflags_lo;

  fpu_int fpu_int0(
    .fp_rs1_i(fp_exe_data_r.rs1_val)
    ,.fp_rs2_i(fp_exe_data_r.rs2_val)
    ,.fpu_int_op_i(fp_exe_ctrl_r.fp_decode.fpu_int_op)
    ,.fp_rm_i(fp_exe_ctrl_r.rm)

    ,.result_o(fpu_int_result_lo)
    ,.fflags_o(fpu_int_fflags_lo)
  );

  // FPU div sqrt - this writes back to FP regfile.
  logic fdiv_fsqrt_v_li;
  logic fdiv_fsqrt_ready_and_lo;
  logic fdiv_fsqrt_v_lo;
  logic [fpu_recoded_data_width_gp-1:0] fdiv_fsqrt_result_lo;
  fflags_s fdiv_fsqrt_fflags_lo;
  logic [reg_addr_width_lp-1:0] fdiv_fsqrt_rd_lo;
  logic fdiv_fsqrt_yumi_li;

  fpu_fdiv_fsqrt fpu_fdiv_fsqrt0 (
    .clk_i(clk_i)
    ,.reset_i(reset_i)

    ,.v_i(fdiv_fsqrt_v_li)
    ,.rd_i(fp_exe_ctrl_r.rd)
    ,.rm_i(fp_exe_ctrl_r.rm)
    ,.fp_rs1_i(fp_exe_data_r.rs1_val)
    ,.fp_rs2_i(fp_exe_data_r.rs2_val)
    ,.fsqrt_i(fp_exe_ctrl_r.fp_decode.is_fsqrt_op)
    ,.ready_and_o(fdiv_fsqrt_ready_and_lo)

    ,.v_o(fdiv_fsqrt_v_lo)
    ,.result_o(fdiv_fsqrt_result_lo)
    ,.fflags_o(fdiv_fsqrt_fflags_lo)
    ,.sqrtOpOut_o()
    ,.rd_o(fdiv_fsqrt_rd_lo)
    ,.yumi_i(fdiv_fsqrt_yumi_li)
  );


  

  //////////////////////////////
  //                          //
  //        MEM STAGE         //
  //                          //
  //////////////////////////////

  bsg_dff_reset_en #(
    .width_p($bits(mem_ctrl_signals_s))
  ) mem_ctrl_pipeline (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.en_i(mem_ctrl_en)
    ,.data_i(mem_ctrl_n)
    ,.data_o(mem_ctrl_r)
  );

  bsg_dff_en #(
    .width_p($bits(mem_data_signals_s))
  ) mem_data_pipeline (
    .clk_i(clk_i)
    ,.en_i(mem_data_en)
    ,.data_i(mem_data_n)
    ,.data_o(mem_data_r)
  );

  logic dmem_v_li;
  logic dmem_w_li;
  logic [data_width_p-1:0] dmem_data_li;
  logic [dmem_addr_width_lp-1:0] dmem_addr_li;
  logic [data_mask_width_lp-1:0] dmem_mask_li;
  logic [data_width_p-1:0] dmem_data_lo;

  bsg_mem_1rw_sync_mask_write_byte #(
    .els_p(dmem_size_p)
    ,.data_width_p(data_width_p)
    ,.latch_last_read_p(1)
  ) dmem (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.v_i(dmem_v_li)
    ,.w_i(dmem_w_li)
    ,.addr_i(dmem_addr_li)
    ,.data_i(dmem_data_li)
    ,.write_mask_i(dmem_mask_li)
    ,.data_o(dmem_data_lo)
  );

  assign remote_dmem_data_o = dmem_data_lo;

  // local load buffer
  //
  logic local_load_en;
  logic local_load_en_r;
  logic [data_width_p-1:0] local_load_data_r;

  bsg_dff_reset #(
    .width_p(1)
  ) local_load_en_dff (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.data_i(local_load_en)
    ,.data_o(local_load_en_r)
  );

  bsg_dff_en_bypass #(
    .width_p(data_width_p)
  ) local_load_buffer (
    .clk_i(clk_i)
    ,.en_i(local_load_en_r)
    ,.data_i(dmem_data_lo)
    ,.data_o(local_load_data_r)
  );

  // local load packer
  //
  logic [data_width_p-1:0] local_load_packed_data;

  load_packer local_lp (
    .mem_data_i(local_load_data_r)
    ,.unsigned_load_i(mem_ctrl_r.is_load_unsigned)
    ,.byte_load_i(mem_ctrl_r.is_byte_op)
    ,.hex_load_i(mem_ctrl_r.is_hex_op)
    ,.part_sel_i(mem_ctrl_r.byte_sel)
    ,.load_data_o(local_load_packed_data) 
  );

  // load reservation registers
  logic reserved_r;
  logic [dmem_addr_width_lp-1:0] reserved_addr_r;

  logic make_reserve;
  logic break_reserve;

  // synopsys sync_set_reset "reset_i"
  always_ff @ (posedge clk_i) begin
    if (reset_i) begin
      reserved_r <= 1'b0;
      reserved_addr_r <= '0;
    end
    else begin
      if (make_reserve) begin
        reserved_r <= 1'b1;
        reserved_addr_r <= dmem_addr_li;
        // synopsys translate_off
        if (debug_p)
          $display("[INFO][VCORE] making reservation. t=%0t, addr=%x, x=%0d, y=%0d", $time, dmem_addr_li, global_x_i, global_y_i);
        // synopsys translate_on
      end
      else if (break_reserve) begin
        reserved_r <= 1'b0;
        // synopsys translate_off
        if (debug_p)
          $display("[INFO][VCORE] breaking reservation. t=%0t, x=%0d, y=%0d.", $time, global_x_i, global_y_i);
        // synopsys translate_on
      end
    end
  end


  //////////////////////////////
  //                          //
  //        WB STAGE          //
  //                          //
  //////////////////////////////

  bsg_dff_reset #(
    .width_p($bits(wb_ctrl_signals_s))
  ) wb_ctrl_pipeline (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.data_i(wb_ctrl_n)
    ,.data_o(wb_ctrl_r)
  );

  bsg_dff #(
    .width_p($bits(wb_data_signals_s))
  ) wb_data_pipeline (
    .clk_i(clk_i)
    ,.data_i(wb_data_n)
    ,.data_o(wb_data_r)
  );

  //////////////////////////////
  //                          //
  //    FLW WB STAGE          //
  //                          //
  //////////////////////////////

  bsg_dff_reset_en #(
    .width_p($bits(flw_wb_ctrl_signals_s))
  ) flw_wb_ctrl_pipeline (
    .clk_i(clk_i)
    ,.reset_i(reset_i)
    ,.en_i(flw_wb_ctrl_en)
    ,.data_i(flw_wb_ctrl_n)
    ,.data_o(flw_wb_ctrl_r)
  );

  bsg_dff_en #(
    .width_p($bits(flw_wb_data_signals_s))
  ) flw_wb_data_pipeline (
    .clk_i(clk_i)
    ,.en_i(flw_wb_data_en)
    ,.data_i(flw_wb_data_n)
    ,.data_o(flw_wb_data_r)
  );

  logic select_remote_flw;
  logic [data_width_p-1:0] flw_data;
  bsg_mux #(
    .width_p(data_width_p)
    ,.els_p(2)
  ) flw_recFN_mux (
    .data_i({float_remote_load_resp_data_i, flw_wb_data_r.rf_data})
    ,.sel_i(select_remote_flw)
    ,.data_o(flw_data)
  );

  logic [fpu_recoded_data_width_gp-1:0] flw_recoded_data;
  fNToRecFN #(
    .expWidth(fpu_recoded_exp_width_gp)
    ,.sigWidth(fpu_recoded_sig_width_gp)
  ) flw_to_RecFN (
    .in(flw_data)
    ,.out(flw_recoded_data)
  );


  //////////////////////////////
  //                          //
  //      CONTROL LOGIC       //
  //                          //
  //////////////////////////////

  // IF stall signals
  logic stall_icache_store;

  // ID stall signals
  logic stall_depend_long_op;
  logic stall_depend_local_load;
  logic stall_depend_imul;
  logic stall_bypass;
  logic stall_lr_aq;
  logic stall_fence;
  logic stall_amo_aq;
  logic stall_amo_rl;
  logic stall_remote_req;
  logic stall_remote_credit;
  logic stall_fdiv_busy;
  logic stall_idiv_busy;
  logic stall_fcsr;
  logic stall_barrier;

  // MEM stall signals
  logic stall_remote_ld_wb;
  logic stall_ifetch_wait;
  
  // FP_WB stall signals
  logic stall_remote_flw_wb;

  wire stall_id = stall_depend_long_op
    | stall_depend_local_load
    | stall_depend_imul
    | stall_bypass
    | stall_lr_aq
    | stall_fence
    | stall_amo_aq
    | stall_amo_rl
    | stall_remote_req
    | stall_remote_credit
    | stall_fdiv_busy
    | stall_idiv_busy
    | stall_fcsr
    | stall_barrier;

  wire stall_all = stall_icache_store
    | stall_remote_ld_wb
    | stall_ifetch_wait
    | stall_remote_flw_wb;


  // flush condition
  // 1) branch/jalr mispredict
  // 2) mret in EXE
  // 3) interrupt taken
  wire flush = (branch_mispredict | jalr_mispredict) | (exe_r.decode.is_mret_op) | interrupt_ready;
  wire icache_miss_in_pipe = id_r.icache_miss | exe_r.icache_miss | mem_ctrl_r.icache_miss | wb_ctrl_r.icache_miss;

  // ID stage is not stalled and not flushed.
  wire id_issue = ~stall_id & ~stall_all & ~flush;


  // Next PC logic
  always_comb begin
    icache_read_pc_plus4_li = 1'b0;
    if (reset_down) begin
      pc_n = pc_init_val_i;
    end
    else if (wb_ctrl_r.icache_miss) begin
      pc_n = pc_r;
    end
    else if (interrupt_ready) begin
      if (remote_interrupt_ready) begin
        pc_n = `REMOTE_INTERRUPT_JUMP_ADDR;
      end
      else begin
        pc_n = `TRACE_INTERRUPT_JUMP_ADDR;
      end
    end
    else if (exe_r.decode.is_mret_op) begin
      pc_n = mepc_r;
    end
    else if (branch_mispredict) begin
      pc_n = alu_jump_now
        ? exe_r.pred_or_jump_addr[2+:pc_width_lp]
        : exe_r.pc_plus4[2+:pc_width_lp];
    end
    else if (jalr_mispredict) begin
      pc_n = alu_jalr_addr;
    end
    else if (decode.is_branch_op & icache_branch_predicted_taken_lo) begin
      pc_n = pred_or_jump_addr;
    end
    else if (decode.is_jal_op | decode.is_jalr_op) begin
      pc_n = pred_or_jump_addr;
    end
    else begin
      if (can_dual_issue & ~icache_miss & ~stall_all & ~stall_id & ~flush) begin
        icache_read_pc_plus4_li = 1'b0; // PC advances by 2; disable energy-saving to avoid missed SRAM read
        pc_n = pc_plus4 + 1'b1;  // +8 bytes (2 instructions)
      end else begin
        icache_read_pc_plus4_li = 1'b1;
        pc_n = pc_plus4;          // +4 bytes (1 instruction)
      end
    end
  end
  
  // debug printing for interrupt and mret
  // synopsys translate_off

  always_ff @ (negedge clk_i) begin
    if (~reset_i & ~stall_all & interrupt_ready) begin
      if (remote_interrupt_ready) begin
        $display("[INFO][VCORE] Remote interrupt taken. t=%0t, x=%0d, y=%0d, mepc=%h",
          $time, global_x_i, global_y_i, {npc_r, 2'b00});
      end
      else begin
        $display("[INFO][VCORE] Trace interrupt taken. t=%0t, x=%0d, y=%0d, mepc=%h",
          $time, global_x_i, global_y_i, {npc_r, 2'b00});
      end
    end

    if (~reset_i & ~stall_all & exe_r.decode.is_mret_op) begin
      $display("[INFO][VCORE] mret called. t=%0t, x=%0d, y=%0d, mepc=%h",
        $time, global_x_i, global_y_i, {mepc_r, 2'b00});
    end

/*    if (jalr_mispredict)
      $display("[INFO][VCORE] jalr_mispredict. t=%0t, x=%0d, y=%0d, true=%x pred=%x\n", 
	       $time, global_x_i, global_y_i, 
	       { alu_jalr_addr, 2'b00 },
	       { exe_r.pred_or_jump_addr[2+:pc_width_lp], 2'b00 }
	       );
 */
  end
  // synopsys translate_on



  // icache logic
  wire read_icache = (icache_miss_in_pipe & ~flush)
    ? wb_ctrl_r.icache_miss
    : (~icache_miss | flush | reset_down);

  assign icache_v_li = icache_v_i | ifetch_v_i
    | (read_icache & ~reset_i & ~stall_all & ~(stall_id & ~flush));

  assign icache_w_li = icache_v_i | ifetch_v_i;

  assign icache_w_pc = ifetch_v_i
    ? {pc_r[pc_width_lp-1:lg_icache_block_size_in_words_lp], ifetch_count_r}
    : icache_pc_i;

  assign icache_winstr = ifetch_v_i
    ? ifetch_instr_i
    : icache_instr_i;

  assign icache_yumi_o = icache_v_i & ~ifetch_v_i;

  assign icache_flush = flush | icache_miss_in_pipe;
  
  assign stall_icache_store = icache_v_i & icache_yumi_o;


  // M8 Helper: Define full 32-bit byte addresses for instructions in the pair
  // pc_plus4 tracks the word address of instruction_2.
  // So (pc_plus4 << 2) is the byte-address of instruction_2 + 4 = instruction_1 + 8.
  wire [data_width_p-1:0] pc_plus4_val;
  wire [data_width_p-1:0] pc_plus8_val;
  assign pc_plus4_val = {{(data_width_p-pc_width_lp-2){1'b0}}, pc_plus4, 2'b0};
  assign pc_plus8_val = {{(data_width_p-pc_width_lp-2){1'b0}}, pc_plus4 + 1'b1, 2'b0};

  // IF -> ID
  always_comb begin    /*// common case
    id_n = '{
      pc_plus4: {{(data_width_p-pc_width_lp-2){1'b0}}, pc_plus4, 2'b0},
      pred_or_jump_addr: {{(data_width_p-pc_width_lp-2){1'b0}}, pred_or_jump_addr, 2'b0},
      instruction: instruction,
      decode: decode,
      fp_decode: fp_decode,
      icache_miss: 1'b0,
      valid: 1'b1,
      branch_predicted_taken:  icache_branch_predicted_taken_lo
    };

    if (stall_all) begin
      id_en = 1'b0;
    end*/
    // common case - single issue
    id_n = '{
      pc_plus4: {{(data_width_p-pc_width_lp-2){1'b0}}, pc_plus4, 2'b0},
      pred_or_jump_addr: {{(data_width_p-pc_width_lp-2){1'b0}}, pred_or_jump_addr, 2'b0},
      instruction: instruction,
      decode: decode,
      fp_decode: fp_decode,
      icache_miss: 1'b0,
      valid: 1'b1,
      branch_predicted_taken: icache_branch_predicted_taken_lo
    };

    // dual issue defaults
    fp_id_n = '0;
    dual_issue_n = 1'b0;

    if (stall_all) begin
      id_en = 1'b0;
    end

    else begin
      if (reset_down | flush) begin
        id_en = 1'b1;
        id_n = '0;
      end    
      else if (stall_id) begin
        id_en = 1'b0;
        dual_issue_n = dual_issue_r;    // M6 FIX: Preserve dual-issue status during stall!
      end
      // When stall_id is high, icache miss should not be flushing ID.
      else if (icache_miss_in_pipe | icache_flush_r_lo) begin
        id_en = 1'b1;
        id_n = '0;
      end
      else if (icache_miss) begin
        id_en = 1'b1;
        id_n = '{
          pc_plus4: {{(data_width_p-pc_width_lp-2){1'b0}}, pc_plus4, 2'b0},
          pred_or_jump_addr: '0,
          instruction: '0,
          decode: '0,
          fp_decode: '0,
          icache_miss: 1'b1,
          valid: 1'b0,
          branch_predicted_taken: 1'b0
        };
      end
      // Override for dual issue
      if (can_dual_issue & ~icache_miss & ~stall_all & ~stall_id & ~flush & ~icache_miss_in_pipe & ~icache_flush_r_lo) begin
        id_en = 1'b1;
        id_n.instruction = int_instr_selected;
        id_n.decode = int_decode_selected;
        id_n.fp_decode = '0;
        id_n.pc_plus4 = swap_pair ? pc_plus8_val : pc_plus4_val; // M8 FIX: INT instr gets its own correct pc+4

        fp_id_n = '{
          pc_plus4: swap_pair ? pc_plus4_val : pc_plus8_val,
          pred_or_jump_addr: '0,
          instruction: fp_instr_selected,
          decode: fp_decode_full_selected,
          fp_decode: fp_fp_decode_selected,
          icache_miss: 1'b0,
          valid: 1'b1,
          branch_predicted_taken: 1'b0
        };
        dual_issue_n = 1'b1;
      end
      else if (~stall_id) begin
        id_en = 1'b1;
      end
    end
    
    // M4 Dual Issue: Sync fp_id pipeline enable with main id_en
    fp_id_en = id_en;
  end


  // regfile read
  wire rf_read_en = ~(stall_id | stall_all);
  assign int_rf_read[0] = id_n.decode.read_rs1 & rf_read_en;
  assign int_rf_read[1] = id_n.decode.read_rs2 & rf_read_en;
  //assign float_rf_read[0] = id_n.decode.read_frs1 & rf_read_en;
  //assign float_rf_read[1] = id_n.decode.read_frs2 & rf_read_en;
  //assign float_rf_read[2] = id_n.decode.read_frs3 & rf_read_en;
  assign float_rf_read[0] = (can_dual_issue 
    ? fp_decode_full_selected.read_frs1 : id_n.decode.read_frs1) & rf_read_en;
  assign float_rf_read[1] = (can_dual_issue 
    ? fp_decode_full_selected.read_frs2 : id_n.decode.read_frs2) & rf_read_en;
  assign float_rf_read[2] = (can_dual_issue 
    ? fp_decode_full_selected.read_frs3 : id_n.decode.read_frs3) & rf_read_en;
  //

  // helpful control signals;
  wire [reg_addr_width_lp-1:0] id_rs1 = id_r.instruction.rs1;
  wire [reg_addr_width_lp-1:0] id_rs2 = id_r.instruction.rs2;
  wire [reg_addr_width_lp-1:0] id_rs3 = id_r.instruction[31:27];
  wire [reg_addr_width_lp-1:0] id_rd = id_r.instruction.rd;
  wire remote_req_in_exe = lsu_remote_req_v_lo;
  wire local_load_in_exe = lsu_dmem_v_lo & ~lsu_dmem_w_lo;
  wire id_rs1_non_zero = id_rs1 != '0;
  wire id_rs2_non_zero = id_rs2 != '0;
  wire id_rd_non_zero = id_rd != '0;
  wire int_remote_load_in_exe = remote_req_in_exe & exe_r.decode.is_load_op & exe_r.decode.write_rd;
  wire float_remote_load_in_exe = remote_req_in_exe & exe_r.decode.is_load_op & exe_r.decode.write_frd;
  wire fdiv_fsqrt_in_fp_exe = fp_exe_ctrl_r.fp_decode.is_fdiv_op | fp_exe_ctrl_r.fp_decode.is_fsqrt_op;
  wire remote_credit_pending = (out_credits_used_i != '0);
  wire id_rs1_equal_exe_rd = (id_rs1 == exe_r.instruction.rd);
  wire id_rs2_equal_exe_rd = (id_rs2 == exe_r.instruction.rd);
  wire id_rs3_equal_exe_rd = (id_rs3 == exe_r.instruction.rd);
  wire id_rs1_equal_fp_exe_rd = (id_rs1 == fp_exe_ctrl_r.rd);
  wire id_rs2_equal_fp_exe_rd = (id_rs2 == fp_exe_ctrl_r.rd);
  wire id_rs3_equal_fp_exe_rd = (id_rs3 == fp_exe_ctrl_r.rd);
  wire id_rs1_equal_mem_rd = (id_rs1 == mem_ctrl_r.rd_addr);
  wire id_rs2_equal_mem_rd = (id_rs2 == mem_ctrl_r.rd_addr);
  wire id_rs3_equal_mem_rd = (id_rs3 == mem_ctrl_r.rd_addr);
  wire id_rs1_equal_wb_rd = (id_rs1 == wb_ctrl_r.rd_addr);
  wire id_rs2_equal_wb_rd = (id_rs2 == wb_ctrl_r.rd_addr);

  // stall_depend_long_op (idiv, fdiv, remote_load, atomic)
  wire rs1_sb_clear_now = id_r.decode.read_rs1 & (id_rs1 == int_sb_clear_id) & int_sb_clear & id_rs1_non_zero; 
  wire frs2_sb_clear_now = id_r.decode.read_frs2 & (id_rs2 == float_sb_clear_id) & float_sb_clear;

  assign stall_depend_long_op = (int_dependency | float_dependency)
    | (id_r.decode.is_fp_op
        ? rs1_sb_clear_now
        : frs2_sb_clear_now);
  

  // stall_depend_local_load (lw, flw, lr, lr.aq)
  // M5 Fix: Both id_r and fp_id_r might read float registers and need a stall!
  wire fp_id_rs1_equal_exe_rd = dual_issue_r & fp_id_r.valid & (fp_id_r.instruction.rs1 == exe_r.instruction.rd);
  wire fp_id_rs2_equal_exe_rd = dual_issue_r & fp_id_r.valid & (fp_id_r.instruction.rs2 == exe_r.instruction.rd);
  wire fp_id_rs3_equal_exe_rd = dual_issue_r & fp_id_r.valid & (fp_id_r.instruction[31:27] == exe_r.instruction.rd);

  wire id_read_frs1_conflict = id_r.decode.read_frs1 & id_rs1_equal_exe_rd;
  wire fp_read_frs1_conflict = (dual_issue_r & fp_id_r.decode.read_frs1) & fp_id_rs1_equal_exe_rd;
  
  wire id_read_frs2_conflict = id_r.decode.read_frs2 & id_rs2_equal_exe_rd;
  wire fp_read_frs2_conflict = (dual_issue_r & fp_id_r.decode.read_frs2) & fp_id_rs2_equal_exe_rd;
  
  wire id_read_frs3_conflict = id_r.decode.read_frs3 & id_rs3_equal_exe_rd;
  wire fp_read_frs3_conflict = (dual_issue_r & fp_id_r.decode.read_frs3) & fp_id_rs3_equal_exe_rd;

  assign stall_depend_local_load = local_load_in_exe &
    ((id_r.decode.read_rs1  & id_rs1_equal_exe_rd & exe_r.decode.write_rd & id_rs1_non_zero)
    |(id_r.decode.read_rs2  & id_rs2_equal_exe_rd & exe_r.decode.write_rd & id_rs2_non_zero)
    |((id_read_frs1_conflict|fp_read_frs1_conflict) & exe_r.decode.write_frd)
    |((id_read_frs2_conflict|fp_read_frs2_conflict) & exe_r.decode.write_frd)
    |((id_read_frs3_conflict|fp_read_frs3_conflict) & exe_r.decode.write_frd));


  // stall_depend_imul
  assign stall_depend_imul = exe_r.decode.is_imul_op &
    ((id_r.decode.read_rs1 & id_rs1_equal_exe_rd & id_rs1_non_zero)
    |(id_r.decode.read_rs2 & id_rs2_equal_exe_rd & id_rs2_non_zero));


  // stall_bypass
  // M5 Fix: We MUST check bypassing stalls for both pipes.
  wire fp_id_rs1_equal_fp_exe_rd = dual_issue_r & fp_id_r.valid & (fp_id_r.instruction.rs1 == fp_exe_ctrl_r.rd);
  wire fp_id_rs2_equal_fp_exe_rd = dual_issue_r & fp_id_r.valid & (fp_id_r.instruction.rs2 == fp_exe_ctrl_r.rd);
  wire fp_id_rs3_equal_fp_exe_rd = dual_issue_r & fp_id_r.valid & (fp_id_r.instruction[31:27] == fp_exe_ctrl_r.rd);
  
  wire fp_id_rs1_equal_mem_rd = dual_issue_r & fp_id_r.valid & (fp_id_r.instruction.rs1 == mem_ctrl_r.rd_addr);
  wire fp_id_rs2_equal_mem_rd = dual_issue_r & fp_id_r.valid & (fp_id_r.instruction.rs2 == mem_ctrl_r.rd_addr);
  wire fp_id_rs3_equal_mem_rd = dual_issue_r & fp_id_r.valid & (fp_id_r.instruction[31:27] == mem_ctrl_r.rd_addr);

  wire stall_bypass_fp_frs = 
     ((id_r.decode.read_frs1 & id_rs1_equal_fp_exe_rd) | ((dual_issue_r & fp_id_r.decode.read_frs1) & fp_id_rs1_equal_fp_exe_rd)) & fp_exe_ctrl_r.fp_decode.is_fpu_float_op
    |((id_r.decode.read_frs2 & id_rs2_equal_fp_exe_rd) | ((dual_issue_r & fp_id_r.decode.read_frs2) & fp_id_rs2_equal_fp_exe_rd)) & fp_exe_ctrl_r.fp_decode.is_fpu_float_op
    |((id_r.decode.read_frs3 & id_rs3_equal_fp_exe_rd) | ((dual_issue_r & fp_id_r.decode.read_frs3) & fp_id_rs3_equal_fp_exe_rd)) & fp_exe_ctrl_r.fp_decode.is_fpu_float_op
    |((id_r.decode.read_frs1 & (id_rs1 == fpu1_rd_r)) | ((dual_issue_r & fp_id_r.decode.read_frs1) & (fp_id_r.instruction.rs1 == fpu1_rd_r))) & fpu1_v_r
    |((id_r.decode.read_frs2 & (id_rs2 == fpu1_rd_r)) | ((dual_issue_r & fp_id_r.decode.read_frs2) & (fp_id_r.instruction.rs2 == fpu1_rd_r))) & fpu1_v_r
    |((id_r.decode.read_frs3 & (id_rs3 == fpu1_rd_r)) | ((dual_issue_r & fp_id_r.decode.read_frs3) & (fp_id_r.instruction[31:27] == fpu1_rd_r))) & fpu1_v_r
    |((id_r.decode.read_frs1 & id_rs1_equal_mem_rd) | ((dual_issue_r & fp_id_r.decode.read_frs1) & fp_id_rs1_equal_mem_rd)) & mem_ctrl_r.write_frd
    |((id_r.decode.read_frs2 & id_rs2_equal_mem_rd) | ((dual_issue_r & fp_id_r.decode.read_frs2) & fp_id_rs2_equal_mem_rd)) & mem_ctrl_r.write_frd
    |((id_r.decode.read_frs3 & id_rs3_equal_mem_rd) | ((dual_issue_r & fp_id_r.decode.read_frs3) & fp_id_rs3_equal_mem_rd)) & mem_ctrl_r.write_frd;

  wire stall_bypass_fp_rs1 = (id_r.decode.read_rs1 & id_rs1_non_zero) &
    ((id_rs1_equal_fp_exe_rd & fp_exe_ctrl_r.fp_decode.is_fpu_int_op)
    |((id_rs1 == imul_rd_lo) & imul_v_lo)
    |(id_rs1_equal_exe_rd & exe_r.decode.write_rd)
    |(id_rs1_equal_mem_rd & mem_ctrl_r.write_rd)
    |(id_rs1_equal_wb_rd & wb_ctrl_r.write_rd));
  

  wire stall_bypass_int_frs2 = id_r.decode.read_frs2 &
    ((id_rs2_equal_fp_exe_rd & fp_exe_ctrl_r.fp_decode.is_fpu_float_op)
    |((id_rs2 == fpu1_rd_r) & fpu1_v_r)
    |((id_rs2 == fpu_float_rd_lo) & fpu_float_v_lo)
    |(id_rs2_equal_mem_rd & mem_ctrl_r.write_frd)
    |((id_rs2 == flw_wb_ctrl_r.rd_addr) & flw_wb_ctrl_r.valid));
    

  assign stall_bypass = id_r.decode.is_fp_op
    ? (stall_bypass_fp_frs | stall_bypass_fp_rs1)
    : stall_bypass_int_frs2 | (dual_issue_r ? stall_bypass_fp_frs : 1'b0);

  // stall_lr_aq
  // LIVELOCK FIX: Disabled to break LR→LR.AQ self-deadlock.
  // When a second LR.W.AQ arrives while reserved_r is already set from a
  // previous LR, this stall prevents the pipeline from ever reaching the SC
  // that would clear the reservation. The fix lets the new LR.AQ execute,
  // overwriting the old reservation. The subsequent SC for the old reservation
  // will fail (return 1), which is correct per RISC-V spec.
  assign stall_lr_aq = 1'b0;

  // stall_fence
  assign stall_fence = id_r.decode.is_fence_op & (remote_credit_pending | remote_req_in_exe);
  
  // stall_amo_aq
  assign stall_amo_aq = aq_r & ~aq_clear &
    (id_r.decode.is_load_op
    |id_r.decode.is_store_op
    |id_r.decode.is_amo_op
    |id_r.decode.is_lr_aq_op
    |id_r.decode.is_lr_op);

  // stall_amo_rl
  // If there is a remote request in EXE, there is a technically remote request pending, even if the credit counter has not yet been decremented.
  assign stall_amo_rl = id_r.decode.is_amo_op & id_r.decode.is_amo_rl
    & (remote_credit_pending | remote_req_in_exe);


  // stall_remote_req
  logic [lg_fwd_fifo_els_lp-1:0] remote_req_counter_r;
  wire local_mem_op_restore = (lsu_dmem_v_lo & ~exe_r.decode.is_lr_op & ~exe_r.decode.is_lr_aq_op) & ~stall_all;
  wire id_remote_req_op = (id_r.decode.is_load_op | id_r.decode.is_store_op | id_r.decode.is_amo_op | id_r.icache_miss);
  wire memory_op_issued = id_remote_req_op & id_issue;
  wire [lg_fwd_fifo_els_lp-1:0] remote_req_available =
    remote_req_counter_r +
    remote_req_credit_i +
    local_mem_op_restore +
    invalid_eva_access_i;

  always_ff @ (posedge clk_i) begin
    if (reset_i)
      remote_req_counter_r <= (lg_fwd_fifo_els_lp)'(fwd_fifo_els_p);
    else
      remote_req_counter_r <= remote_req_available - memory_op_issued;
  end 

  assign stall_remote_req = id_remote_req_op & (remote_req_available == '0);
  
  // stall_remote_credit
  logic credit_cout;
  logic [credit_counter_width_p-1:0] credit_sum;
  assign {credit_cout, credit_sum} = out_credits_used_i + (remote_req_in_exe
                                                          ? (exe_r.icache_miss ? icache_block_size_in_words_p : 1)
                                                          : '0);
  assign stall_remote_credit = id_remote_req_op & ((credit_sum >= credit_limit_r) | credit_cout);

  // stall_fdiv_busy
  assign stall_fdiv_busy = ((id_r.fp_decode.is_fdiv_op | id_r.fp_decode.is_fsqrt_op)
                          |(dual_issue_r & (fp_id_r.fp_decode.is_fdiv_op | fp_id_r.fp_decode.is_fsqrt_op)))
                         & (fdiv_fsqrt_ready_and_lo
                            ? (fp_exe_ctrl_r.fp_decode.is_fdiv_op | fp_exe_ctrl_r.fp_decode.is_fsqrt_op)
                            : 1'b1);

  // stall_idiv_busy
  assign stall_idiv_busy = id_r.decode.is_idiv_op & (idiv_ready_and_lo
    ? exe_r.decode.is_idiv_op
    : 1'b1);

  // stall_fcsr
  assign stall_fcsr = (id_r.decode.is_csr_op)
    & ((id_r.instruction[31:20] == `RV32_CSR_FFLAGS_ADDR)
      |(id_r.instruction[31:20] == `RV32_CSR_FCSR_ADDR))
    & (fp_exe_ctrl_r.fp_decode.is_fpu_float_op
      |fp_exe_ctrl_r.fp_decode.is_fpu_int_op
      |fp_exe_ctrl_r.fp_decode.is_fdiv_op
      |fp_exe_ctrl_r.fp_decode.is_fsqrt_op
      |(~fdiv_fsqrt_ready_and_lo)
      |fdiv_fsqrt_v_lo
      |fpu1_v_r
      |fpu_float_v_lo);


  // FP_EXE forwarding mux control logic
  //
  wire [reg_addr_width_lp-1:0] fp_pipe_rs1 = dual_issue_r ? fp_id_r.instruction.rs1 : id_r.instruction.rs1;
  wire [reg_addr_width_lp-1:0] fp_pipe_rs2 = dual_issue_r ? fp_id_r.instruction.rs2 : id_r.instruction.rs2;
  wire [reg_addr_width_lp-1:0] fp_pipe_rs3 = dual_issue_r ? fp_id_r.instruction[31:27] : id_r.instruction[31:27];

  assign select_rs1_to_fp_exe = dual_issue_r ? fp_id_r.decode.read_rs1 : id_r.decode.read_rs1;
  // Port A forwarding
  wire frs1_fwd_a = (dual_issue_r ? fp_id_r.decode.read_frs1 : id_r.decode.read_frs1) & (fp_pipe_rs1 == float_rf_waddr) & float_rf_wen;
  wire frs2_fwd_a = (dual_issue_r ? fp_id_r.decode.read_frs2 : id_r.decode.read_frs2) & (fp_pipe_rs2 == float_rf_waddr) & float_rf_wen;
  wire frs3_fwd_a = (dual_issue_r ? fp_id_r.decode.read_frs3 : id_r.decode.read_frs3) & (fp_pipe_rs3 == float_rf_waddr) & float_rf_wen;

  // Port B forwarding (active when FLW WB + FPU float write concurrently)
  wire frs1_fwd_b = (dual_issue_r ? fp_id_r.decode.read_frs1 : id_r.decode.read_frs1) & (fp_pipe_rs1 == float_rf_waddr_b) & float_rf_wen_b;
  wire frs2_fwd_b = (dual_issue_r ? fp_id_r.decode.read_frs2 : id_r.decode.read_frs2) & (fp_pipe_rs2 == float_rf_waddr_b) & float_rf_wen_b;
  wire frs3_fwd_b = (dual_issue_r ? fp_id_r.decode.read_frs3 : id_r.decode.read_frs3) & (fp_pipe_rs3 == float_rf_waddr_b) & float_rf_wen_b;

  assign frs1_forward_v = frs1_fwd_a | frs1_fwd_b;
  assign frs2_forward_v = frs2_fwd_a | frs2_fwd_b;
  assign frs3_forward_v = frs3_fwd_a | frs3_fwd_b;

  // WAW between ports is prevented by waw_float_hazard at pairing time,
  // so fwd_a and fwd_b are mutually exclusive for the same register.
  assign frs1_fwd_data = frs1_fwd_b ? float_rf_wdata_b : float_rf_wdata;
  assign frs2_fwd_data = frs2_fwd_b ? float_rf_wdata_b : float_rf_wdata;
  assign frs3_fwd_data = frs3_fwd_b ? float_rf_wdata_b : float_rf_wdata;

  // EXE forwarding mux control logic
  // [0] = exe
  // [1] = mem
  // [2] = wb
  logic [2:0] has_forward_data_rs1;
  logic [2:0] has_forward_data_rs2;

  assign has_forward_data_rs1[0] =
    ((exe_r.decode.write_rd & id_rs1_equal_exe_rd)
    |(fp_exe_ctrl_r.fp_decode.is_fpu_int_op & id_rs1_equal_fp_exe_rd))
    & id_rs1_non_zero;
  assign has_forward_data_rs1[1] =
    ((mem_ctrl_r.write_rd & id_rs1_equal_mem_rd)
    |(imul_v_lo & (imul_rd_lo == id_rs1)))
    & id_rs1_non_zero;
  assign has_forward_data_rs1[2] =
    wb_ctrl_r.write_rd & id_rs1_equal_wb_rd
    & id_rs1_non_zero;

  bsg_priority_encode #(
    .width_p(3)
    ,.lo_to_hi_p(1)
  ) rs1_forward_pe0 (
    .i(has_forward_data_rs1)
    ,.addr_o(rs1_forward_sel)
    ,.v_o(rs1_forward_v)
  );

  assign has_forward_data_rs2[0] =
    ((exe_r.decode.write_rd & id_rs2_equal_exe_rd)
    |(fp_exe_ctrl_r.fp_decode.is_fpu_int_op & id_rs2_equal_fp_exe_rd))
    & id_rs2_non_zero;
  assign has_forward_data_rs2[1] =
    ((mem_ctrl_r.write_rd & id_rs2_equal_mem_rd)
    |(imul_v_lo & (imul_rd_lo == id_rs2)))
    & id_rs2_non_zero;
  assign has_forward_data_rs2[2] =
    wb_ctrl_r.write_rd & id_rs2_equal_wb_rd
    & id_rs2_non_zero;

  bsg_priority_encode #(
    .width_p(3)
    ,.lo_to_hi_p(1)
  ) rs2_forward_pe0 (
    .i(has_forward_data_rs2)
    ,.addr_o(rs2_forward_sel)
    ,.v_o(rs2_forward_v)
  );


  // AMO aq control
  assign aq_set = (id_r.decode.is_amo_op & id_r.decode.is_amo_aq) & id_issue;
  assign aq_clear = int_rf_wen & (int_rf_waddr == aq_rd_r);


  // FCSR control
  assign fcsr_v_li = (id_r.decode.is_csr_op) & id_issue; 
  assign fcsr_funct3_li = id_r.instruction.funct3;
  assign fcsr_rs1_li = id_r.instruction.rs1;
  assign fcsr_data_li = rs1_val_to_exe[7:0];
  assign fcsr_addr_li = id_r.instruction[31:20];


  // interrupt / CSR control
  assign mcsr_we_li = (id_r.decode.is_csr_op) & id_issue;
  assign mcsr_data_li = rs1_val_to_exe;
  assign mcsr_instr_executed_li = id_r.valid & id_issue & mstatus_r.mie; // trace interrupt pending can be set outside interrupt.
  assign mcsr_interrupt_entered_li = interrupt_ready & ~stall_all;
  assign mcsr_mret_called_li = exe_r.decode.is_mret_op & ~stall_all;
  assign mcsr_npc_r_li = npc_r;
  
  // barrier control
  assign mcsr_barsend_li = id_r.decode.is_barsend_op & id_issue;
  assign stall_barrier = id_r.decode.is_barrecv_op & (barrier_data_i != barrier_data_o);

  // ID -> EXE
  // update npc_r, when the pipeline is not stalled, and there is a valid instruction in EXE/FP_EXE;
  always_comb begin
    // common case
    exe_n = '{
      pc_plus4: id_r.pc_plus4,
      valid: id_r.valid,
      pred_or_jump_addr: id_r.pred_or_jump_addr,
      instruction: id_r.instruction,
      decode: id_r.decode,
      rs1_val: rs1_val_to_exe,
      // rs2_val carries csr load values
      // if csr addr matches any of fcsr addr, then fcsr_data_v_lo will be asserted.
      rs2_val: (id_r.decode.is_csr_op
                    ? (fcsr_data_v_lo
                      ? (data_width_p)'(fcsr_data_lo)
                      : mcsr_data_lo)
                    : rs2_val_to_exe),
      mem_addr_op2: mem_addr_op2,
      icache_miss: id_r.icache_miss,
      branch_predicted_taken: id_r.branch_predicted_taken
    };

    if (stall_all) begin
      exe_en = 1'b0;
      npc_write_en = 1'b0;
    end
    else begin
      npc_write_en = (exe_r.valid & mstatus_r.mie) | exe_r.decode.is_mret_op;
      if (flush | stall_id) begin
        exe_en = 1'b1;
        exe_n = '0;
      end
      else if (id_r.decode.is_fp_op) begin
        // for fp_op, we still want to keep track of npc_r.
        // so we set the valid and pc_plus4.
        exe_en = 1'b1;
        exe_n = '{
          pc_plus4: id_r.pc_plus4,
          valid: id_r.valid,
          pred_or_jump_addr: '0,
          instruction: '0,
          decode: '0,
          rs1_val: '0,
          rs2_val: '0,
          mem_addr_op2: '0,
          icache_miss: 1'b0,
          branch_predicted_taken: 1'b0
        };
      end
      else begin
        exe_en = 1'b1;
      end
    end
  end

  // idiv input control
  assign idiv_v_li = exe_r.decode.is_idiv_op & ~stall_all;

  // int scoreboard set logic
  assign int_sb_score = ~stall_all & (exe_r.decode.is_idiv_op | exe_r.decode.is_amo_op | int_remote_load_in_exe);
  assign int_sb_score_id = exe_r.instruction.rd;  

  // exe_result
  assign exe_result = fp_exe_ctrl_r.fp_decode.is_fpu_int_op
    ? fpu_int_result_lo
    : alu_or_csr_result;

  // remote request control
  assign remote_req_v_o = lsu_remote_req_v_lo & ~stall_all;

  // ID -> FP_EXE
  wire [2:0] fp_pipe_funct3 = dual_issue_r ? fp_id_r.instruction.funct3 : id_r.instruction.funct3;
  frm_e fpu_rm;
  assign fpu_rm = frm_e'((fp_pipe_funct3 == eDYN)
    ? frm_r
    : fp_pipe_funct3);

  always_comb begin
    fp_exe_ctrl_n = '{
      rd: id_r.instruction.rd,
      fp_decode: id_r.fp_decode,
      rm: fpu_rm
    };
    fp_exe_data_n = '{
      rs1_val: frs1_to_fp_exe,
      rs2_val: frs2_to_fp_exe,
      rs3_val: frs3_to_fp_exe
    };

    if (stall_all) begin
      fp_exe_ctrl_en = 1'b0;
      fp_exe_data_en = 1'b0;
    end
    // DUAL ISSUE: FP instruction from fp_id_r
    else if (dual_issue_r & fp_id_r.valid) begin
      if (flush | stall_id) begin
        // Put nop in fp_exe to avoid firing the same instruction repeatedly
        fp_exe_ctrl_en = 1'b1;
        fp_exe_ctrl_n.fp_decode.is_fpu_float_op = 1'b0;
        fp_exe_ctrl_n.fp_decode.is_fpu_int_op   = 1'b0;
        fp_exe_ctrl_n.fp_decode.is_fdiv_op  = 1'b0;
        fp_exe_ctrl_n.fp_decode.is_fsqrt_op = 1'b0;
        fp_exe_data_en = 1'b0;
      end
      else begin
        fp_exe_ctrl_en = 1'b1;
        fp_exe_data_en = 1'b1;
        fp_exe_ctrl_n = '{
          rd: fp_id_r.instruction.rd,
          fp_decode: fp_id_r.fp_decode,
          rm: fpu_rm
        };
      end
    end
    else begin
      if (flush | stall_id | ~id_r.decode.is_fp_op) begin
        // put nop in fp_exe.
        // we hold the data inputs steady in the case of a stall,
        // or if there is not a floating point operation
        // to avoid unnecessarily toggling of the FP unit
        fp_exe_ctrl_en = 1'b1;
        fp_exe_ctrl_n.fp_decode.is_fpu_float_op = 1'b0;
        fp_exe_ctrl_n.fp_decode.is_fpu_int_op   = 1'b0;
        fp_exe_ctrl_n.fp_decode.is_fdiv_op  = 1'b0;
        fp_exe_ctrl_n.fp_decode.is_fsqrt_op = 1'b0;
        fp_exe_data_en = 1'b0;
      end
      else begin
        fp_exe_ctrl_en = 1'b1;
        fp_exe_data_en = 1'b1;
      end
    end
  end  

  // fdiv control 
  assign fdiv_fsqrt_v_li = fdiv_fsqrt_in_fp_exe & ~stall_all;

  // FP scoreboard set logic
  assign float_sb_score = ~stall_all & (fdiv_fsqrt_in_fp_exe | float_remote_load_in_exe);
  assign float_sb_score_id = fdiv_fsqrt_in_fp_exe
    ? fp_exe_ctrl_r.rd
    : exe_r.instruction.rd;


  // EXE,FP_EXE -> MEM
  always_comb begin
    // common case
    mem_ctrl_n = '{
      rd_addr: exe_r.instruction.rd,
      write_rd: exe_r.decode.write_rd,
      write_frd: exe_r.decode.write_frd,
      is_byte_op: exe_r.decode.is_byte_op,
      is_hex_op: exe_r.decode.is_hex_op,
      is_load_unsigned: exe_r.decode.is_load_unsigned,
      local_load: local_load_in_exe,
      byte_sel: lsu_byte_sel_lo,
      icache_miss: exe_r.icache_miss
    };
    mem_data_n = '{
      exe_result: alu_or_csr_result
    };

    fcsr_fflags_v_li[0] = 1'b0;
    fcsr_fflags_li[0] = fpu_int_fflags_lo;

    if (stall_all) begin
      mem_ctrl_en = 1'b0;
      mem_data_en = 1'b0;
    end
    else if (exe_r.decode.is_idiv_op | (remote_req_in_exe & ~exe_r.icache_miss)) begin
      mem_ctrl_en = 1'b1;
      mem_data_en = 1'b1;
      mem_ctrl_n = '0;
      mem_data_n = '0;
    end
    else if (fp_exe_ctrl_r.fp_decode.is_fpu_int_op) begin
      fcsr_fflags_v_li[0] = 1'b1;
      mem_ctrl_en = 1'b1;
      mem_data_en = 1'b1;
      mem_ctrl_n = '{
        rd_addr: fp_exe_ctrl_r.rd,
        write_rd: 1'b1,
        write_frd: 1'b0,
        is_byte_op: 1'b0,
        is_hex_op: 1'b0,
        is_load_unsigned: 1'b0,
        local_load: 1'b0,
        byte_sel: '0,
        icache_miss: 1'b0
      };      
      mem_data_n = '{
        exe_result: fpu_int_result_lo
      };
    end
    else begin
      mem_ctrl_en = 1'b1;
      mem_data_en = 1'b1;
    end
  end  

 
  // DMEM ctrl logic
  always_comb begin
    if (stall_all) begin
      dmem_v_li = remote_dmem_v_i;
      dmem_w_li = remote_dmem_w_i;
      dmem_addr_li = remote_dmem_addr_i;
      dmem_data_li = remote_dmem_data_i;
      dmem_mask_li = remote_dmem_mask_i;
      remote_dmem_yumi_o = remote_dmem_v_i;
      local_load_en = 1'b0;
    end
    else begin
      if (lsu_dmem_v_lo) begin
        dmem_v_li = 1'b1;
        dmem_w_li = lsu_dmem_w_lo;
        dmem_addr_li = lsu_dmem_addr_lo;
        dmem_data_li = lsu_dmem_data_lo;
        dmem_mask_li = lsu_dmem_mask_lo;
        remote_dmem_yumi_o = 1'b0;
        local_load_en = ~lsu_dmem_w_lo;
      end
      else begin
        dmem_v_li = remote_dmem_v_i;
        dmem_w_li = remote_dmem_w_i;
        dmem_addr_li = remote_dmem_addr_i;
        dmem_data_li = remote_dmem_data_i;
        dmem_mask_li = remote_dmem_mask_i;
        remote_dmem_yumi_o = remote_dmem_v_i;
        local_load_en = 1'b0;
      end
    end
  end

  // reservation logic
  // lr creates a reservation on DMEM address.
  // Any store to this address breaks the reservation.
  // When the reservation is valid, lr.aq stalls until the reservation is broken. 
  assign make_reserve = lsu_reserve_lo & ~stall_all;
  assign break_reserve = reserved_r & (reserved_addr_r == dmem_addr_li) & dmem_v_li & dmem_w_li;

  // stall_ifetch_wait

  assign stall_ifetch_wait = mem_ctrl_r.icache_miss &
    ~((ifetch_count_r == lg_icache_block_size_in_words_lp'(icache_block_size_in_words_p-1)) & ifetch_v_i);

  // mem_result
  assign mem_result = imul_v_lo
    ? imul_result_lo
    : (mem_ctrl_r.local_load
      ? local_load_packed_data
      : mem_data_r.exe_result);

  wire mem_result_valid = imul_v_lo | mem_ctrl_r.write_rd | mem_ctrl_r.write_frd;
 
 
  // MEM -> WB
  always_comb begin
    wb_ctrl_n.write_rd = 1'b0;
    wb_ctrl_n.rd_addr = '0;
    wb_data_n.rf_data = '0;
    wb_ctrl_n.icache_miss = 1'b0;
    wb_ctrl_n.clear_sb = 1'b0;
    int_remote_load_resp_yumi_o = 1'b0;
    idiv_yumi_li = 1'b0;
    stall_remote_ld_wb = 1'b0;

    // int remote_load_resp and icache response are mutually exclusive events.
    if (int_remote_load_resp_force_i) begin
      wb_ctrl_n.write_rd = 1'b1;
      wb_ctrl_n.rd_addr = int_remote_load_resp_rd_i;
      wb_data_n.rf_data = int_remote_load_resp_data_i;
      wb_ctrl_n.clear_sb = 1'b1;
      stall_remote_ld_wb = mem_result_valid | mem_ctrl_r.icache_miss;
      int_remote_load_resp_yumi_o = 1'b1;
    end
    else if (mem_ctrl_r.icache_miss & ifetch_v_i) begin
      wb_ctrl_n.icache_miss = 1'b1;
    end
    else begin
      if (imul_v_lo) begin
        wb_ctrl_n.write_rd = 1'b1;
        wb_ctrl_n.rd_addr = imul_rd_lo;
        wb_data_n.rf_data = imul_result_lo;
      end
      else if (mem_ctrl_r.write_rd) begin
        wb_ctrl_n.write_rd = 1'b1;
        wb_ctrl_n.rd_addr = mem_ctrl_r.rd_addr;
        wb_data_n.rf_data = mem_ctrl_r.local_load
          ? local_load_packed_data
          : mem_data_r.exe_result;
      end
      else begin
        if (int_remote_load_resp_v_i) begin
          wb_ctrl_n.write_rd = 1'b1;
          wb_ctrl_n.rd_addr = int_remote_load_resp_rd_i;
          wb_data_n.rf_data = int_remote_load_resp_data_i;
          wb_ctrl_n.clear_sb = 1'b1;
          int_remote_load_resp_yumi_o = 1'b1;
        end
        else if (idiv_v_lo) begin
          wb_ctrl_n.write_rd = 1'b1;
          wb_ctrl_n.rd_addr = idiv_rd_lo;
          wb_data_n.rf_data = idiv_result_lo;
          wb_ctrl_n.clear_sb = 1'b1;
          idiv_yumi_li = 1'b1;
        end
      end
    end
  end


  // WB 
  assign int_rf_wdata = wb_data_r.rf_data;
  assign int_rf_waddr = wb_ctrl_r.rd_addr;
  assign int_rf_wen = wb_ctrl_r.write_rd;

  // int scoreboard clear logic
  assign int_sb_clear = wb_ctrl_r.write_rd & wb_ctrl_r.clear_sb;
  assign int_sb_clear_id = wb_ctrl_r.rd_addr;


  // MEM -> FLW_WB
  always_comb begin
    flw_wb_ctrl_en = ~stall_all;
    flw_wb_data_en = ~stall_all;
    flw_wb_ctrl_n = '{
      valid: mem_ctrl_r.write_frd,
      rd_addr: mem_ctrl_r.rd_addr
    };
    flw_wb_data_n = '{
      rf_data: local_load_data_r
    };
  end

  
  // FP_WB
  // fcsr exception handling
  // float scoreboard clear logic
  always_comb begin
    stall_remote_flw_wb = 1'b0;

    float_remote_load_resp_yumi_o = 1'b0;
    fdiv_fsqrt_yumi_li = 1'b0;

    float_rf_wen = 1'b0;
    float_rf_waddr = '0;
    float_rf_wdata = '0;

    float_rf_wen_b = 1'b0;
    float_rf_waddr_b = '0;
    float_rf_wdata_b = '0;

    select_remote_flw = 1'b0;

    float_sb_clear = 1'b0;
    float_sb_clear_id = float_remote_load_resp_rd_i;

    fcsr_fflags_v_li[1] = 1'b0;
    fcsr_fflags_li[1] = fpu_float_fflags_lo;
    

    if (float_remote_load_resp_force_i) begin
      select_remote_flw = 1'b1;
      float_rf_wen = 1'b1;
      float_rf_waddr = float_remote_load_resp_rd_i;
      float_rf_wdata = flw_recoded_data;
      float_remote_load_resp_yumi_o = 1'b1;
      stall_remote_flw_wb = flw_wb_ctrl_r.valid | fpu_float_v_lo;

      float_sb_clear = 1'b1;
      float_sb_clear_id = float_remote_load_resp_rd_i;
    end
    else if (flw_wb_ctrl_r.valid) begin
      select_remote_flw = 1'b0;
      float_rf_wen = 1'b1;
      float_rf_waddr = flw_wb_ctrl_r.rd_addr;
      float_rf_wdata = flw_recoded_data;

      // Dual FP writeback: FPU float result via Port B
      if (fpu_float_v_lo) begin
        float_rf_wen_b = 1'b1;
        float_rf_waddr_b = fpu_float_rd_lo;
        float_rf_wdata_b = fpu_float_result_lo;
        fcsr_fflags_v_li[1] = 1'b1;
        fcsr_fflags_li[1] = fpu_float_fflags_lo;
      end
    end
    else if (fpu_float_v_lo) begin
      float_rf_wen = 1'b1;
      float_rf_waddr = fpu_float_rd_lo;
      float_rf_wdata = fpu_float_result_lo;
      fcsr_fflags_v_li[1] = 1'b1;
      fcsr_fflags_li[1] = fpu_float_fflags_lo;
    end
    else begin
      if (fdiv_fsqrt_v_lo) begin
        fdiv_fsqrt_yumi_li = 1'b1;
        float_rf_wen = 1'b1;
        float_rf_waddr = fdiv_fsqrt_rd_lo;
        float_rf_wdata = fdiv_fsqrt_result_lo;

        float_sb_clear = 1'b1;
        float_sb_clear_id = fdiv_fsqrt_rd_lo;

        fcsr_fflags_v_li[1] = 1'b1;
        fcsr_fflags_li[1] = fdiv_fsqrt_fflags_lo;
      end
      else if (float_remote_load_resp_v_i) begin
        select_remote_flw = 1'b1;
        float_rf_wen = 1'b1;
        float_rf_waddr = float_remote_load_resp_rd_i;
        float_rf_wdata = flw_recoded_data;
        float_remote_load_resp_yumi_o = 1'b1;

        float_sb_clear = 1'b1;
        float_sb_clear_id = float_remote_load_resp_rd_i;
      end
    end
  end

  // fpu_float stall control
  assign stall_fpu1_li = stall_all;
  assign stall_fpu2_li = stall_remote_flw_wb;





  // synopsys translate_off
  always_ff @ (negedge clk_i) begin
    if (~reset_i) begin

      if (idiv_v_li) begin
        assert(idiv_ready_and_lo) else $error("idiv_op issued when idiv is not ready.");
      end

      if (fdiv_fsqrt_v_li) begin
        assert(fdiv_fsqrt_ready_and_lo) else $error("fdiv_fsqrt_op issued, when fdiv_fsqrt is not ready.");
      end

      assert(~id_r.decode.unsupported) else $error("Unsupported instruction: %8x", id_r.instruction);
    end
  end
  // synopsys translate_on




  // ============================================
  // M5: Dual Issue Performance Counters
  // ============================================
  // synopsys translate_off
  integer dual_issue_cycle_count;
  integer total_cycle_count;
  integer total_instr_count;
  // #region agent log
  integer float_wport_conflict_count;
  integer dual_issue_first_print;
  integer heartbeat_cyc;
  integer inf_nan_detect_count;
  integer fp_exe_log_count;
  // #endregion

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      dual_issue_cycle_count <= 0;
      total_cycle_count <= 0;
      total_instr_count <= 0;
      // #region agent log
      float_wport_conflict_count <= 0;
      dual_issue_first_print <= 0;
      heartbeat_cyc <= 0;
      inf_nan_detect_count <= 0;
      fp_exe_log_count <= 0;
      // #endregion
    end else begin
      // #region agent log
      // FLW WB + FPU concurrent dual-write count (both succeed via Port A + Port B)
      if (flw_wb_ctrl_r.valid & fpu_float_v_lo & ~float_remote_load_resp_force_i) begin
        float_wport_conflict_count <= float_wport_conflict_count + 1;
      end
      // #endregion
      // #region agent log — Hyp E: Inf/NaN detection on FP RF write
      if (float_rf_wen & (float_rf_wdata[31:30] == 2'b11) & (inf_nan_detect_count < 10)) begin
        inf_nan_detect_count <= inf_nan_detect_count + 1;
        begin
          integer nfh;
          string nfn;
          nfn = $sformatf("/tmp/vanilla_infnan_x%0d_y%0d.log", global_x_i, global_y_i);
          nfh = $fopen(nfn, "a");
          if (nfh) begin
            $fdisplay(nfh, "[INF_NAN] t=%0t #%0d dual_r=%b waddr=f%0d wdata=%h flw_wb=%b fpu_v=%b fdiv_v=%b pc=%h id_instr=%h fp_id_instr=%h fp_id_valid=%b",
              $time, inf_nan_detect_count, dual_issue_r,
              float_rf_waddr, float_rf_wdata,
              flw_wb_ctrl_r.valid, fpu_float_v_lo, fdiv_fsqrt_v_lo,
              pc_r, id_r.instruction, fp_id_r.instruction, fp_id_r.valid);
            $fclose(nfh);
          end
        end
      end
      // #endregion
      // #region agent log — Hyp F/G/H: FP EXE input logging during dual-issue
      if (~stall_all & dual_issue_r & fp_id_r.valid & fp_exe_data_en & (fp_exe_log_count < 30)) begin
        fp_exe_log_count <= fp_exe_log_count + 1;
        begin
          integer efh;
          string efn;
          efn = $sformatf("/tmp/vanilla_fpexe_x%0d_y%0d.log", global_x_i, global_y_i);
          efh = $fopen(efn, "a");
          if (efh) begin
            $fdisplay(efh, "[FPEXE] t=%0t #%0d pc=%h INT=%08h FP=%08h sel_rs1=%b fwd1=%b fwd2=%b fwd3=%b rs1[31:23]=%h rs2[31:23]=%h rs3[31:23]=%h frf_wen=%b frf_wa=%0d frf_wd[31:23]=%h rm=%0d fp_frd=%0d fp_rs1=%0d fp_rs2=%0d",
              $time, fp_exe_log_count, pc_r,
              id_r.instruction, fp_id_r.instruction,
              select_rs1_to_fp_exe, frs1_forward_v, frs2_forward_v, frs3_forward_v,
              frs1_to_fp_exe[31:23], frs2_to_fp_exe[31:23], frs3_to_fp_exe[31:23],
              float_rf_wen, float_rf_waddr, float_rf_wdata[31:23],
              fpu_rm, fp_id_r.instruction.rd, fp_pipe_rs1, fp_pipe_rs2);
            $fclose(efh);
          end
        end
      end
      // #endregion
      if (~stall_all) begin
        heartbeat_cyc <= (heartbeat_cyc >= 199999) ? 0 : heartbeat_cyc + 1;
        if (heartbeat_cyc >= 199999) begin
          begin
            integer fh;
            string fn;
            fn = $sformatf("/tmp/vanilla_heartbeat_x%0d_y%0d.log", global_x_i, global_y_i);
            fh = $fopen(fn, "a");
            if (fh) begin
              $fdisplay(fh, "[HB] cyc=%0d pc=%h stall_all=%b stall_id=%b dual=%b credits=%0d",
                total_cycle_count, pc_r, stall_all, stall_id, dual_issue_r, remote_req_counter_r);
              $fclose(fh);
            end
          end
        end
      end
      // #endregion
      if (~stall_all) begin
        total_cycle_count <= total_cycle_count + 1;
        if (dual_issue_r) begin
          dual_issue_cycle_count <= dual_issue_cycle_count + 1;
          total_instr_count <= total_instr_count + 2;
        end else begin
          total_instr_count <= total_instr_count + 1;
        end
      end
    end
  end

  // #region agent log — Print stats at simulation end (file + display for nostdout)
  final begin
    integer fh;
    string fn;
    fn = $sformatf("/tmp/vanilla_dual_stats_x%0d_y%0d.log", global_x_i, global_y_i);
    fh = $fopen(fn, "w");
    if (fh) begin
      $fdisplay(fh, "[STATS][DUAL] x=%0d y=%0d cycles=%0d dual_cycles=%0d instrs=%0d wport_conflicts=%0d inf_nan=%0d",
        global_x_i, global_y_i, total_cycle_count, dual_issue_cycle_count,
        total_instr_count, float_wport_conflict_count, inf_nan_detect_count);
      $fclose(fh);
    end
    $display("[STATS][DUAL] x=%0d y=%0d cycles=%0d dual_cycles=%0d instrs=%0d wport_conflicts=%0d inf_nan=%0d",
      global_x_i, global_y_i, total_cycle_count, dual_issue_cycle_count,
      total_instr_count, float_wport_conflict_count, inf_nan_detect_count);
  end
  // #endregion
  // synopsys translate_on

endmodule

`BSG_ABSTRACT_MODULE(vanilla_core)
