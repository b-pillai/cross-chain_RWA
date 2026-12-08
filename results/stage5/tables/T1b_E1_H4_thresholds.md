<!-- RQ4 / H4 pre-registered gas threshold evaluation -->
| mode   | action                 |   overhead_pct |   threshold_pct |   extra_gas |   threshold_gas | H4_pass   |
|:-------|:-----------------------|---------------:|----------------:|------------:|----------------:|:----------|
| burn   | Credit                 |          -0    |               5 |        -1   |            5000 | True      |
| burn   | Debit                  |           0    |               5 |         0   |            5000 | True      |
| burn   | Settle                 |           0.14 |               1 |       174.4 |            1000 | True      |
| burn   | Xfer                   |           0.38 |              10 |       151   |            3000 | True      |
| lock   | Credit                 |           0    |               5 |         6.2 |            5000 | True      |
| lock   | Debit                  |           0    |               5 |         0   |            5000 | True      |
| lock   | Settle                 |           0.14 |               1 |       185.2 |            1000 | True      |
| lock   | Xfer                   |           0.38 |              10 |       151   |            3000 | True      |
| burn   | IssuanceBatchPerHolder |          27.51 |              35 |     11117.8 |           15000 | True      |
| burn   | IssuanceMerkleProof    |          76.12 |              25 |     30757.3 |           10000 | False     |
| lock   | IssuanceBatchPerHolder |          27.51 |              35 |     11117.7 |           15000 | True      |
| lock   | IssuanceMerkleProof    |          76.12 |              25 |     30759.8 |           10000 | False     |
