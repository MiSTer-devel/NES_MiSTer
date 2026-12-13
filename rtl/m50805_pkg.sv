// Mitsubishi M50805 register set, shared by the chip and the board that saves it.

package m50805_pkg;

typedef enum logic [1:0] {S_IDLE, S_ARM, S_WAIT, S_PLAY} phase_t;

// Every register of the chip, saved and restored as one vector
typedef struct packed {
	phase_t            state;
	logic              busy_r;
	logic              sync_l;
	logic              ext;              // phrase is fed from DTIN
	logic [2:0]        phrase;
	logic [13:0]       delay;
	logic [13:0]       fc;               // clock within frame, 0..12799
	logic              end_seen;         // end code read; the current frame is the last
	logic              syn_started;
	logic [12:0]       ptr;              // speech-data bit address
	logic [9:0]        rom_a;
	logic              reading;
	logic [3:0]        fld;
	logic [2:0]        fbit;
	logic [5:0]        fsr;
	logic [1:0]        dreq_cnt;
	logic              dreq;
	// Codes of the arriving row (next) and of the row being left (prev). Step 0 still loads
	// the old row after the new row's first bits arrive, so both are kept.
	logic [4:0]        next_e, prev_e;
	logic [5:0]        next_p, prev_p;
	logic [7:0][5:0]   next_k, prev_k;
	logic              syn_on;
	logic [7:0]        slot;             // slot within the window, 0..199
	logic [2:0]        step;             // slot / 25
	logic [4:0]        phase;            // slot % 25
	logic [9:0][8:0]   cur;              // signed E, P, K1..K8
	logic              prev_e_zero;
	logic              exc_on, voiced, have_last;
	logic [7:0]        elapsed;
	logic [12:0]       lfsr;
	logic signed [11:0] u;
	logic [7:0][11:0]  b;                // signed backward values
	logic signed [6:0] sample;
	logic              sample_ok;
	logic [8:0]        drom_addr;
	logic [5:0]        pwm_cnt;
	logic              pwm_neg;
} regs_t;

localparam int SS_BITS = $bits(regs_t);

endpackage
