#!/bin/bash


function log(){
  s=`date "+%y%m%d_%H%M%S:"`
  echo  "$s $1" |tee -a /root/make_deb.log
}

touch /root/make_deb.log
log "step 1: disable unattended-upgrades"
systemctl stop unattended-upgrades apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
systemctl disable unattended-upgrades apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
systemctl mask unattended-upgrades 2>/dev/null || true
pkill -f "/usr/bin/unattended-upgrade" 2>/dev/null || true
sleep 3
set -e
apt update
log "step 2: install docker.io" 
NEEDRESTART_SUSPEND=1 apt install  -y  docker.io 1>/dev/null

dockerScript="run_in_docker_make_deb.sh"

mode="daily"
if  [ "$1" = "daily" ];then
	ver=`date "+%y%m%d%H"`
	basever="14"
	ARCH="arm64"
	VERNum="1"
	ImgPre=daily-images
	ImgSrc="us"
else
	mode="testing"
	ver=$2
	basever=$3
	ARCH=$4
	VERNum=$5
	ImgPre=openfde-images
	if [ "$basever" = "17" ];then
		ImgPre=openfde17-images
	fi
	ImgSrc=$6
fi

if [ "$ARCH" = "arm64" ];then
	AN_IMG=img.tgz
else
	AN_IMG=img64only.tgz
fi

function clearWork() {
	container=$1
	image=$2
	log "stop $container" 
	docker stop $container
	log "rm $container  " 
	docker rm $container
	log "rmi $image" 
	docker rmi $image
	docker rmi $3
}

function publishdeb() {
	ip="172.30.248.58"
	#$1: path
	debname=$2
	version=$3 #means noble jammy kylin uos(eagle) debian(bookworm)
	log "transfer $1 to $ip" 
	args="-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null"
	scp $args $1 root@${ip}:
	if [ $? != 0 ];then
		log "transfer $debname failed"
		exit 1
	fi
	log "publish $2" 
	ssh $args root@${ip} "./pubm.sh $debname $version $mode"
	if [ $? != 0 ];then
		log "publish $debname $version $mode failed"
		exit 1
	fi
	ssh $args root@${ip} "rm  $debname "
	ssh $args root@${ip} "./rm_pac_m.sh $version $mode"
}

function buildPublishClear() {
	mkdir works -p
	cp -a make_deb_data/* works/
	origImg=$1
	newimg=$2
	container=$3
	distribution=$4
	log "update Dockerfile" 
	sed -i "1i\FROM  $origImg" works/Dockerfile
	log "update run in docker make deb" 
	sed -i "/mkdeb/s/version/$ver/" works/$dockerScript
	sed -i "/mkdeb/s/aospver/$basever/" works/$dockerScript
	sed -i "/mkdeb/s/verNum/$VERNum/" works/$dockerScript
	sed -i "/mkdeb/s/arch/$ARCH/" works/$dockerScript
	sed -i "s/ver=aospver/ver=$basever/" works/$dockerScript
	sed -i "s/tags/$ver/" works/$dockerScript
	cp -a /root/img.tgz works/
	cd works
	log "build image $newimg" 
	docker build . -t $newimg
	if [ $? != 0 ];then
		echo "docker build $newimg failed"
		exit 1
	fi
	cd -
	rm -rf works

	log "run $container" 
	docker run -itd --name $container $newimg
	log "cp deb from ${container} to works" 
	mkdir debs -p
	docker cp ${container}:/root/debdir debs/
	debname=`ls debs/debdir`
	publishdeb debs/debdir/$debname $debname $distribution
	if [ $? != 0 ];then
		exit 1
	fi
	rm -rf debs
	clearWork $container $newimg $origImg
}


#pull img.tgz from oss first
log "step 3: copy img.tgz from oss/fde-ci" 
if [ "$ImgSrc" = "us" ];then
	profile="us"
	Endpoint="oss-us-east-1.aliyuncs.com"
	osspath="oss://fde-ci/$ImgPre/$AN_IMG"
else
	profile="default"
	Endpoint="oss-cn-hangzhou-internal.aliyuncs.com"
	osspath="oss://openfde/$ImgPre/$AN_IMG"
fi
aliyun configure switch --profile $profile
set +e
touch /root/oss.log
aliyun ossutil stat -e $Endpoint $osspath
if [ $? != 0 ];then
	log "step 3 $osspath is not exist"
	exit 1
fi
aliyun ossutil cp -e $Endpoint $osspath . > /root/oss.log 2>&1
if [ $? != 0 ];then
	log "step 3 copy $osspath failed"
	exit 1
fi
if [ "$AN_IMG" = "img64only.tgz" ];then
	mv $AN_IMG img.tgz
fi	
aliyun configure switch --profile default
set -e
OSSBUCKET=oss://openfde/system_images
OSSEndpoint=oss-cn-hangzhou-internal.aliyuncs.com

# 系统定义: 发行版:版本:代号:适用的openfde版本(14/17/1417)
# 由发行版和版本生成镜像/容器名，tgz 表示需先解压
systems="ubuntu:24:noble:1417 ubuntu:22:jammy:1417 deepin:beige:beige:14 ubuntu:26:resolute:17 kylin:v10sp1:kylin:1417 uos:v20:uos:1417"

for s in $systems; do
	IFS=: read -r d v c ofv <<< "$s"
	[[ "$ofv" == *"$basever"* ]] || continue
	n=${d}:${v}_work_img; t=${d}_${v}_work; z=-
	case $d in
		ubuntu) f=ubuntu_${v}.04_installed.img; i=ubuntu:${v}.04_installed ;;
		deepin) f=deepin_${v}.img; i=deepin:${v}_work ;;
		kylin) f=kylin_${v}.img; i=kylin:${v}; z=${f}.tgz ;;
		uos) f=uos.img; i=uos:${v}_installed; z=uos_${v}.img.tgz ;;
	esac
	if [ "$ARCH" != arm64 ] && [ "$c" = beige ]; then
		log "only makes deb on ubuntus for non-arm64 archs"; exit 0
	fi
	src=$f
	if [ "$z" != - ]; then src=$z; fi
	log "ossutil cp $OSSBUCKET/$src"
	aliyun ossutil cp -e $OSSEndpoint $OSSBUCKET/$src . 1>/dev/null 2>&1
	if [ "$z" != - ]; then
		tar -xf $z; rm -rf $z
	fi
	log "load $f"; docker load -i $f 1>/dev/null 2>&1; rm -rf $f
	buildPublishClear "$i" "$n" "$t" "$c"
done

