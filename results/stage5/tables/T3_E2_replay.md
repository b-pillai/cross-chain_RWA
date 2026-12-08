<!-- Replays include the cross-destination replay (1 per run) -->
| mode   | config     |   dup_factor |   runs |   replays_attempted |   replays_accepted |   violating_runs |   mean_final_excess | excess_equals_(r-1)*sum(amt)   |
|:-------|:-----------|-------------:|-------:|--------------------:|-------------------:|-----------------:|--------------------:|:-------------------------------|
| burn   | G          |            2 |     10 |                  60 |                  0 |                0 |                 0   |                                |
| burn   | G          |            3 |     10 |                 110 |                  0 |                0 |                 0   |                                |
| burn   | G          |            5 |     10 |                 210 |                  0 |                0 |                 0   |                                |
| burn   | B          |            2 |     10 |                  60 |                  0 |                0 |                 0   |                                |
| burn   | B          |            3 |     10 |                 110 |                  0 |                0 |                 0   |                                |
| burn   | B          |            5 |     10 |                 210 |                  0 |                0 |                 0   |                                |
| burn   | G-minus-G1 |            2 |     10 |                  60 |                 50 |               10 |               267.5 | True                           |
| burn   | G-minus-G1 |            3 |     10 |                 110 |                100 |               10 |               479.2 | True                           |
| burn   | G-minus-G1 |            5 |     10 |                 210 |                200 |               10 |               957.2 | True                           |
| lock   | G          |            2 |     10 |                  60 |                  0 |                0 |                 0   |                                |
| lock   | G          |            3 |     10 |                 110 |                  0 |                0 |                 0   |                                |
| lock   | G          |            5 |     10 |                 210 |                  0 |                0 |                 0   |                                |
| lock   | B          |            2 |     10 |                  60 |                  0 |                0 |                 0   |                                |
| lock   | B          |            3 |     10 |                 110 |                  0 |                0 |                 0   |                                |
| lock   | B          |            5 |     10 |                 210 |                  0 |                0 |                 0   |                                |
| lock   | G-minus-G1 |            2 |     10 |                  60 |                 50 |               10 |               231.3 | True                           |
| lock   | G-minus-G1 |            3 |     10 |                 110 |                100 |               10 |               511.4 | True                           |
| lock   | G-minus-G1 |            5 |     10 |                 210 |                182 |               10 |               858.1 | False                          |
