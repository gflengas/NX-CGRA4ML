// Write-completion probe for one AXI master port.
//
// On NG-ULTRA the SoC can return a write's B response before the burst is
// visible in DDR to the ARM, so the output DMA's completion (and DONE_WRITE)
// could precede a packet's last burst. Here every B response from the port is
// held until a one-beat read of that burst's last beat, issued on the same
// port, returns; only then is B passed to the DMA.
//
// - AW: the last-beat address of each burst (awaddr + (awlen << awsize)) goes
//   into a FIFO at the AW handshake; AW stalls while the FIFO is full.
// - B: one at a time, in order (all writes use one AXI ID): take B, read the
//   FIFO head with ID PROBE_ID, then give B to the DMA and pop.
// - AR: the core's reads and the probe share the port; whichever is offered
//   holds the channel until its handshake (AXI: a valid AR does not change),
//   the probe first when both start together.
// - R: beats with RID == PROBE_ID are the probe's and always accepted, so the
//   probe never blocks the SoC's read return path; others go to the core.
// Verilog-2001 subset accepted by Impulse. Instantiated in axi_cgra4ml_2m.v.
module ngultra_write_probe #(
  parameter ID_WIDTH   = 5,
  parameter ADDR_WIDTH = 32,
  parameter DATA_WIDTH = 128,
  parameter FIFO_BITS  = 4,
  parameter PROBE_ID   = 1
) (
  input  wire                  clk,
  input  wire                  rstn,
  // AW from the core, to the port
  input  wire [ADDR_WIDTH-1:0] s_awaddr,
  input  wire [7:0]            s_awlen,
  input  wire [2:0]            s_awsize,
  input  wire                  s_awvalid,
  output wire                  s_awready,
  output wire                  m_awvalid,
  input  wire                  m_awready,
  // B from the port, to the core
  input  wire [ID_WIDTH-1:0]   m_bid,
  input  wire [1:0]            m_bresp,
  input  wire                  m_bvalid,
  output wire                  m_bready,
  output wire [ID_WIDTH-1:0]   s_bid,
  output wire [1:0]            s_bresp,
  output wire                  s_bvalid,
  input  wire                  s_bready,
  // AR from the core, to the port
  input  wire [ID_WIDTH-1:0]   s_arid,
  input  wire [ADDR_WIDTH-1:0] s_araddr,
  input  wire [7:0]            s_arlen,
  input  wire [2:0]            s_arsize,
  input  wire [1:0]            s_arburst,
  input  wire                  s_arlock,
  input  wire [3:0]            s_arcache,
  input  wire [2:0]            s_arprot,
  input  wire                  s_arvalid,
  output wire                  s_arready,
  output wire [ID_WIDTH-1:0]   m_arid,
  output wire [ADDR_WIDTH-1:0] m_araddr,
  output wire [7:0]            m_arlen,
  output wire [2:0]            m_arsize,
  output wire [1:0]            m_arburst,
  output wire                  m_arlock,
  output wire [3:0]            m_arcache,
  output wire [2:0]            m_arprot,
  output wire                  m_arvalid,
  input  wire                  m_arready,
  // R from the port, to the core
  input  wire [ID_WIDTH-1:0]   m_rid,
  input  wire [DATA_WIDTH-1:0] m_rdata,
  input  wire [1:0]            m_rresp,
  input  wire                  m_rlast,
  input  wire                  m_rvalid,
  output wire                  m_rready,
  output wire [ID_WIDTH-1:0]   s_rid,
  output wire [DATA_WIDTH-1:0] s_rdata,
  output wire [1:0]            s_rresp,
  output wire                  s_rlast,
  output wire                  s_rvalid,
  input  wire                  s_rready
);
  localparam DEPTH = 1 << FIFO_BITS;
  localparam [2:0] BEAT_SIZE = DATA_WIDTH == 256 ? 3'd5 : DATA_WIDTH == 128 ? 3'd4 :
                               DATA_WIDTH == 64 ? 3'd3 : 3'd2;

  // Last-beat address FIFO, written at each AW handshake.
  reg [ADDR_WIDTH-1:0] last_addr [0:DEPTH-1];
  reg [FIFO_BITS:0] wr_ptr, rd_ptr;
  wire fifo_full  = (wr_ptr[FIFO_BITS] != rd_ptr[FIFO_BITS]) &&
                    (wr_ptr[FIFO_BITS-1:0] == rd_ptr[FIFO_BITS-1:0]);
  wire fifo_empty = wr_ptr == rd_ptr;

  assign m_awvalid = s_awvalid && !fifo_full;
  assign s_awready = m_awready && !fifo_full;
  wire aw_fire = m_awvalid && m_awready;

  // B: idle -> issue probe AR -> wait probe R -> hand B to the core.
  localparam [1:0] B_IDLE = 2'd0, B_AR = 2'd1, B_R = 2'd2, B_OUT = 2'd3;
  reg [1:0] b_state;
  reg [ID_WIDTH-1:0] b_id;
  reg [1:0] b_resp;

  assign m_bready = b_state == B_IDLE && !fifo_empty;
  assign s_bvalid = b_state == B_OUT;
  assign s_bid    = b_id;
  assign s_bresp  = b_resp;

  wire probe_arvalid = b_state == B_AR;

  // AR: a lock holds whichever source is offered until its handshake.
  localparam [1:0] L_NONE = 2'd0, L_CORE = 2'd1, L_PROBE = 2'd2;
  reg [1:0] lock;
  wire sel_probe = lock == L_PROBE || (lock == L_NONE && probe_arvalid);
  wire sel_core  = !sel_probe;

  assign m_arvalid = sel_probe ? probe_arvalid : s_arvalid;
  assign m_arid    = sel_probe ? PROBE_ID[ID_WIDTH-1:0] : s_arid;
  assign m_araddr  = sel_probe ? last_addr[rd_ptr[FIFO_BITS-1:0]] : s_araddr;
  assign m_arlen   = sel_probe ? 8'd0 : s_arlen;
  assign m_arsize  = sel_probe ? BEAT_SIZE : s_arsize;
  assign m_arburst = sel_probe ? 2'b01 : s_arburst;
  assign m_arlock  = sel_probe ? 1'b0 : s_arlock;
  assign m_arcache = sel_probe ? 4'b0010 : s_arcache;
  assign m_arprot  = sel_probe ? 3'b000 : s_arprot;
  assign s_arready = sel_core && m_arready;
  wire probe_ar_fire = sel_probe && probe_arvalid && m_arready;

  // R: the probe's beats are always accepted.
  wire r_probe = m_rid == PROBE_ID[ID_WIDTH-1:0];
  assign s_rvalid = m_rvalid && !r_probe;
  assign m_rready = r_probe ? 1'b1 : s_rready;
  assign s_rid    = m_rid;
  assign s_rdata  = m_rdata;
  assign s_rresp  = m_rresp;
  assign s_rlast  = m_rlast;
  wire probe_r_done = m_rvalid && r_probe && m_rlast;

  always @(posedge clk) begin
    if (!rstn) begin
      wr_ptr  <= 0;
      rd_ptr  <= 0;
      b_state <= B_IDLE;
      b_id    <= 0;
      b_resp  <= 2'b00;
      lock    <= L_NONE;
    end else begin
      if (aw_fire) begin
        last_addr[wr_ptr[FIFO_BITS-1:0]] <= s_awaddr + ({{(ADDR_WIDTH-8){1'b0}}, s_awlen} << s_awsize);
        wr_ptr <= wr_ptr + 1'b1;
      end

      if (m_arvalid && m_arready)
        lock <= L_NONE;
      else if (m_arvalid)
        lock <= sel_probe ? L_PROBE : L_CORE;

      case (b_state)
        B_IDLE: if (m_bvalid && m_bready) begin
                  b_id    <= m_bid;
                  b_resp  <= m_bresp;
                  b_state <= B_AR;
                end
        B_AR:   if (probe_ar_fire) b_state <= B_R;
        B_R:    if (probe_r_done)  b_state <= B_OUT;
        B_OUT:  if (s_bready) begin
                  rd_ptr  <= rd_ptr + 1'b1;
                  b_state <= B_IDLE;
                end
        default: b_state <= B_IDLE;
      endcase
    end
  end
endmodule
