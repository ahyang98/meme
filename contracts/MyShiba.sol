// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

// 代币税功能：实现交易税机制，对每笔代币交易征收一定比例的税费，并将税费分配给特定的地址或用于特定的用途。
// 流动性池集成：设计并实现与流动性池的交互功能，支持用户向流动性池添加和移除流动性。
// 交易限制功能：设置合理的交易限制，如单笔交易最大额度、每日交易次数限制等，防止恶意操纵市场。
interface IUniswapV2Factory {
    function createPair(address tokenA, address tokenB) external returns (address pair);
}

interface IUniswapV2Router01 {
    function factory() external pure returns (address);
    function WETH() external pure returns (address);
}

interface IUniswapV2Router02 is IUniswapV2Router01 {
    function addLiquidityETH(
        address token,
        uint amountTokenDesired,
        uint amountTokenMin,
        uint amountETHMin,
        address to,
        uint deadline
    ) external payable returns (uint amountToken, uint amountETH, uint liquidity);

    function removeLiquidtyETH(
        address token,
        uint liquidity,
        uint amountTokenMin,
        uint amountETHMin,
        address to,
        uint deadline
    ) external returns (uint amountToken, uint amountETH);

    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint amountIn,
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    ) external;
}

contract ShibaToken is ERC20, Ownable, ReentrancyGuard {
    uint8 private constant _DECIMALS = 18;
    uint256 public constant MAX_BPS = 10000; // 100%

    uint256 public buyTaxBps = 300; // 3%
    uint256 public sellTaxBps = 500; // 5%
    uint256 public transferTaxBps = 0; 
    uint256 public maxTaxBps = 1000; // 10%

    address public taxWallet;
    address public liquidityPool;

    uint256 public maxTxAmount; //单笔交易最大Token额度
    uint256 public maxWalletAmount; //单个钱包最大Token持有额度
    uint256 public dailyTxLimit = 20; //每日交易次数限制

    mapping(address => bool) public isExcludedFromTax; //免税白名单
    mapping(address => bool) public isExcludedFromLimits; //交易限制白名单

    mapping(address => uint256) public lastTxDay; //记录用户最后交易的日子
    mapping(address => uint8) public txCountToday; //记录用户当天交易次数

    IUniswapV2Router02 public router;
    address public pair; //主交易对地址(本token/WETH)
    mapping(address => bool) public isAMM; //自动做市商地址

    uint256 public swapThreshold; //触发扣税的阈值token数量
    bool private inSwap; //防重入锁
    uint256 public liquidityBps = 5000; //扣税中用于添加流动性的比例，默认50%

    bool public tradingEnabled = false; //交易开关

    event TaxesUpdated(uint256 buyTaxBps, uint256 sellTaxBps, uint256 transferTaxBps);
    event LimitsUpdated(uint256 maxTxAmount, uint256 maxWalletAmount, uint256 dailyTxLimit);
    event RouterSet(address router);
    event PairSet(address pair);
    event SwapThresholdSet(uint256 threshold);
    event LiquidityBpsSet(uint256 bps);
    event TradingEnabled();

    constructor(
        string memory _name,
        string memory _symbol,
        uint256 _initialSupply,
        address _router,
        address _taxWallet,
        address _liquidityPool
    ) ERC20(_name, _symbol) Ownable(_msgSender()) {
        require(_taxWallet != address(0), "Invalid tax wallet");
        require(_router != address(0), "Invalid router address");
        require(_liquidityPool != address(0), "Invalid liquidity pool address");

        _mint(_msgSender(), _initialSupply);
        
        router = IUniswapV2Router02(_router);
        taxWallet = _taxWallet;
        liquidityPool = _liquidityPool;
        
        pair = IUniswapV2Factory(router.factory()).createPair(address(this), router.WETH());
        isAMM[pair] = true;

        uint256 totalSupply = totalSupply();
        maxTxAmount = (totalSupply * 100 )/ MAX_BPS; // 1%
        maxWalletAmount = (totalSupply * 200 )/ MAX_BPS; // 2%
        swapThreshold = (totalSupply * 10) / MAX_BPS; // 0

        isExcludedFromTax[_msgSender()] = true;
        isExcludedFromTax[address(this)] = true;
        isExcludedFromTax[_taxWallet] = true;
        isExcludedFromTax[_liquidityPool] = true;
        isExcludedFromTax[address(router)] = true;

        isExcludedFromLimits[_msgSender()] = true;
        isExcludedFromLimits[address(this)] = true;
        isExcludedFromLimits[_taxWallet] = true;
        isExcludedFromLimits[_liquidityPool] = true;
        isExcludedFromLimits[address(router)] = true;
    }

    function enableTrading() external onlyOwner {
        tradingEnabled = true;
        emit TradingEnabled();        
    }

    function setTaxes(uint256 _buyTaxBps, uint256 _sellTaxBps, uint256 _transferTaxBps) external onlyOwner {
        require(_buyTaxBps <= maxTaxBps, "Buy tax too high");
        require(_sellTaxBps <= maxTaxBps, "Sell tax too high");
        require(_transferTaxBps <= maxTaxBps, "Transfer tax too high");

        buyTaxBps = _buyTaxBps;
        sellTaxBps = _sellTaxBps;
        transferTaxBps = _transferTaxBps;

        emit TaxesUpdated(_buyTaxBps, _sellTaxBps, _transferTaxBps);
    }

    function setMaxTaxes(uint256 _maxTaxBps) external onlyOwner {
        require(_maxTaxBps <= MAX_BPS, "Max tax too high");
        maxTaxBps = _maxTaxBps;
    }

    function setLimits(uint256 _maxTxAmount, uint256 _maxWalletAmount, uint256 _dailyTxLimit) external onlyOwner {
        maxTxAmount = _maxTxAmount;
        maxWalletAmount = _maxWalletAmount;
        dailyTxLimit = _dailyTxLimit;
        emit LimitsUpdated(_maxTxAmount, _maxWalletAmount, _dailyTxLimit);
    }

    function setWhitelist(address account, bool excludedFromTax, bool excludedFromLimits) external onlyOwner {
        isExcludedFromTax[account] = excludedFromTax;
        isExcludedFromLimits[account] = excludedFromLimits;
    }

    function setRouter(address _router) external onlyOwner {
        require(_router != address(0), "Invalid router address");
        router = IUniswapV2Router02(_router);
        emit RouterSet(_router);
    }

    function setPair(address _pair, bool _isAMM) external onlyOwner {
        require(_pair != address(0), "Invalid pair address");
        pair = _pair;
        isAMM[_pair] = _isAMM;
        emit PairSet(_pair);
    }

    function setSwapThreshold(uint256 _threshold) external onlyOwner {
        swapThreshold = _threshold;
        emit SwapThresholdSet(_threshold);
    }

    function setLiquidityBps(uint256 _bps) external onlyOwner {
        require(_bps <= MAX_BPS, "Bps too high");
        liquidityBps = _bps;
        emit LiquidityBpsSet(_bps);
    }

    function setTaxWallet(address _taxWallet) external onlyOwner {
        require(_taxWallet != address(0), "Invalid tax wallet");
        taxWallet = _taxWallet;
    }

    function setLiquidityPool(address _liquidityPool) external onlyOwner {
        require(_liquidityPool != address(0), "Invalid liquidity pool");
        liquidityPool = _liquidityPool;
    }

    function addLiquidityETHManual(uint256 tokenAmount, uint256  minToken, uint256 minETH, uint256 deadline) external payable nonReentrant {
        require(balanceOf(address(this)) >= tokenAmount, "Insufficient tokens in contract");
        _approve(address(this), address(router), tokenAmount);
        transferWithTax(_msgSender(), address(this), tokenAmount);
        router.addLiquidityETH{value: address(this).balance}(
            address(this),
            tokenAmount,
            minToken,
            minETH,
            liquidityPool,
            deadline
        );
    }

    function removeLiquidityETHManual(uint256 liquidity, uint256 minToken, uint256 minETH, uint256 deadline) external nonReentrant {        
        router.removeLiquidtyETH(
            address(this),
            liquidity,
            minToken,
            minETH,
            _msgSender(),
            deadline
        );
    }

    function transferWithTax(address sender, address recipient, uint256 amount) internal {
        require(sender != address(0), "ERC20: transfer from the zero address");
        require(recipient != address(0), "ERC20: transfer to the zero address");
        require(amount > 0, "Transfer amount must be greater than zero");

        if (!tradingEnabled) {
            require(isExcludedFromLimits[sender] || isExcludedFromLimits[recipient], "Trading is not enabled yet");
        }

        //交易限制
        if (!isExcludedFromLimits[sender] && !isExcludedFromLimits[recipient]) {
            //单笔交易限制
            require(amount <= maxTxAmount, "Exceeds max transaction amount");

            //每日交易次数限制
            uint256 currentDay = block.timestamp / 1 days;
            if (lastTxDay[sender] < currentDay) {
                lastTxDay[sender] = currentDay;
                txCountToday[sender] = 0;
            }
            txCountToday[sender]++;
            require(txCountToday[sender] <= dailyTxLimit, "Exceeds daily transaction limit");

            //钱包持有量限制
            //卖出时不检查接收方余额
            if (!isAMM[recipient]) {
                require(balanceOf(recipient) + amount <= maxWalletAmount, "Exceeds max wallet amount");
            }
        }

        uint256 taxBps = 0;
        if (isAMM[sender]) {
            //买入
            taxBps = buyTaxBps;
        } else if (isAMM[recipient]) {
            //卖出
            taxBps = sellTaxBps;
        } else {
            //转账
            taxBps = transferTaxBps;
        }

        if (isExcludedFromTax[sender] || isExcludedFromTax[recipient]) {
            taxBps = 0;
        }

        uint256 taxAmount = (amount * taxBps) / MAX_BPS;
        uint256 transferAmount = amount - taxAmount;

        //自动扣税和添加流动性
        if (!inSwap && isAMM[recipient] ) {
            uint256 contractTokenBal = balanceOf(address(this)); 
            if (contractTokenBal >= swapThreshold) {                                    
                _handleTaxes(contractTokenBal);
            }            
        }

        return _transfer(sender, recipient, transferAmount);
    }

    function _handleTaxes(uint256 taxTokenAmount) private nonReentrant {
        inSwap = true;

        uint256 liquidityTokens = (taxTokenAmount * liquidityBps) / MAX_BPS;        
        uint256 walletTokens = taxTokenAmount - liquidityTokens;

        uint256 tokens = liquidityTokens / 2;
        uint256 tokensToSwapEth = liquidityTokens - tokens;

        uint256 initialETHBalance = address(this).balance;

        //交换代币为ETH
        _swapTokensForETH(tokensToSwapEth + walletTokens);
        uint256 ethGained = address(this).balance - initialETHBalance;
        uint256 ethlp = (ethGained * tokensToSwapEth) / (tokensToSwapEth + walletTokens);
        uint256 ethWallet = ethGained - ethlp;

        if (tokens > 0 && ethlp > 0) {
            //添加流动性
            _addLiquidity(tokens, ethlp);
        }

        if (ethWallet > 0) {
            //转账到税收钱包
            (bool success, ) = taxWallet.call{value: ethWallet}("");
            require(success, "Transfer to tax wallet failed");
        }

        inSwap = false;
    }

    function _swapTokensForETH(uint256 tokenAmount) private {
        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = router.WETH();

        _approve(address(this), address(router), tokenAmount);

        router.swapExactTokensForETHSupportingFeeOnTransferTokens(
            tokenAmount,
            0, // accept any amount of ETH
            path,
            address(this),
            block.timestamp
        );
    }

    function _addLiquidity(uint256 tokenAmount, uint256 ethAmount) private {
        _approve(address(this), address(router), tokenAmount);

        router.addLiquidityETH{value: ethAmount}(
            address(this),
            tokenAmount,
            0, // slippage is unavoidable
            0, // slippage is unavoidable
            liquidityPool,
            block.timestamp
        );
    }

    receive() external payable {}
       
}
